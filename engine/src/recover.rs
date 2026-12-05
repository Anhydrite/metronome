//! What went wrong, whether waiting helps, and when to try again.
//!
//! A failed turn is not one thing. A provider rationing its usage says "resets in
//! 3h 15m": retrying in thirty seconds burns three attempts without ever reaching
//! the window, which is exactly how a night was lost. So a failure is classified
//! into a closed cause, the announced window is parsed, and the next attempt is
//! planned on *that* window. Everything else that a retry cannot fix stays parked
//! for a human.

use crate::annex::Annex;

/// How many times the engine may re-plan one turn by itself.
pub const MAX_ATTEMPTS: u32 = 3;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure {
    /// A closed name: `quota`, `timeout`, `network`, `unknown`.
    pub cause: String,
    /// Whether the same attempt can succeed again without a human.
    pub transient: bool,
    /// The wait the provider announced, in seconds.
    pub retry_in: Option<u64>,
    /// One line of what was actually printed, bounded.
    pub message: String,
}

pub fn classify(text: &str) -> Failure {
    let lowered = text.to_lowercase();
    let quota = ["usage limit", "quota", "429", "too many requests", "rate limit"];
    let timeout = ["timed out", "timeout"];
    let network = ["connection reset", "connection refused", "no such host", "network is unreachable"];

    let (cause, transient) = if quota.iter().any(|needle| lowered.contains(needle)) {
        ("quota", true)
    } else if timeout.iter().any(|needle| lowered.contains(needle)) {
        ("timeout", true)
    } else if network.iter().any(|needle| lowered.contains(needle)) {
        ("network", true)
    } else {
        ("unknown", false)
    };

    let message: String = text
        .lines()
        .rev()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("")
        .chars()
        .take(300)
        .collect();

    Failure { cause: cause.to_string(), transient, retry_in: window_secs(text), message }
}

/// The wait a message announces: `resets in 3h 15m`, `retry after 90s`,
/// `try again in 5 minutes`. `None` when nothing is announced.
pub fn window_secs(text: &str) -> Option<u64> {
    let lowered = text.to_lowercase();
    let cues = ["resets in ", "reset in ", "retry in ", "retry after ", "try again in ", "in "];
    for cue in cues {
        let Some(at) = lowered.find(cue) else { continue };
        let rest = &lowered[at + cue.len()..];
        let mut total: u64 = 0;
        let mut seen = false;
        let mut number = String::new();
        let mut chars = rest.chars().peekable();
        while let Some(ch) = chars.next() {
            if ch.is_ascii_digit() {
                number.push(ch);
                continue;
            }
            // A space may separate the number from its unit ("5 minutes"), so it
            // must not clear the number being read.
            if ch.is_whitespace() {
                continue;
            }
            let unit = ch;
            if number.is_empty() || !unit.is_alphabetic() {
                if seen {
                    break;
                }
                number.clear();
                continue;
            }
            let value: u64 = number.parse().ok()?;
            number.clear();
            let factor = match unit {
                's' => 1,
                'm' => 60,
                'h' => 3600,
                'd' => 86400,
                _ => return if seen { Some(total) } else { None },
            };
            total += value * factor;
            seen = true;
            // `3h 15m`: whitespace then another number continues the window.
            while matches!(chars.peek(), Some(c) if c.is_whitespace() || *c == ',') {
                chars.next();
            }
            if !matches!(chars.peek(), Some(c) if c.is_ascii_digit()) {
                break;
            }
        }
        if seen {
            return Some(total.max(1));
        }
    }
    None
}

/// Whether this task may be tried again now.
pub fn due(annex: &Annex, now: u64) -> bool {
    annex.phase == "blocked"
        && annex.attempts < MAX_ATTEMPTS
        && annex.failure.as_deref().map(|cause| matches!(cause, "quota" | "timeout" | "network")).unwrap_or(false)
        && annex.next_attempt_at.map(|at| at <= now).unwrap_or(false)
}

/// How long to wait before the next attempt: the announced window, else a short
/// backoff that grows with the attempt.
pub fn wait_secs(failure: &Failure, attempts: u32) -> u64 {
    if let Some(window) = failure.retry_in {
        return window;
    }
    30 * 2u64.saturating_pow(attempts.saturating_sub(1))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_usage_limit_is_transient_and_its_window_is_read() {
        let text = "API error (429): GoUsageLimitError: usage limit reached, resets in 3h 15m";
        let failure = classify(text);
        assert_eq!(failure.cause, "quota");
        assert!(failure.transient);
        assert_eq!(failure.retry_in, Some(3 * 3600 + 15 * 60));
        assert!(failure.message.contains("resets in 3h 15m"), "{}", failure.message);
    }

    #[test]
    fn seconds_minutes_and_days_are_read() {
        assert_eq!(window_secs("retry after 90s"), Some(90));
        assert_eq!(window_secs("try again in 5 minutes"), Some(300));
        assert_eq!(window_secs("resets in 1d 2h"), Some(86_400 + 7_200));
        assert_eq!(window_secs("nothing announced here"), None);
    }

    #[test]
    fn network_and_timeout_are_transient_and_nothing_else_is() {
        assert_eq!(classify("connection reset by peer").cause, "network");
        assert_eq!(classify("the check timed out after 600s").cause, "timeout");
        let other = classify("tests/docs.sh: assertion failed: missing heading");
        assert_eq!(other.cause, "unknown");
        assert!(!other.transient, "a real failure is not retried by the engine");
        assert_eq!(other.retry_in, None);
    }

    #[test]
    fn the_wait_is_the_window_then_a_growing_backoff() {
        let quota = classify("usage limit, resets in 2h");
        assert_eq!(wait_secs(&quota, 1), 7_200);
        let plain = classify("connection reset");
        assert_eq!(wait_secs(&plain, 1), 30);
        assert_eq!(wait_secs(&plain, 2), 60);
    }

    #[test]
    fn a_retry_is_due_only_past_its_window_and_under_the_cap() {
        let mut annex = Annex::new("T-1", "blocked");
        annex.failure = Some("quota".to_string());
        annex.next_attempt_at = Some(1_000);
        assert!(!due(&annex, 999));
        assert!(due(&annex, 1_000));
        annex.attempts = MAX_ATTEMPTS;
        assert!(!due(&annex, 10_000), "the cap stops the engine trying forever");
        annex.attempts = 1;
        annex.failure = Some("unknown".to_string());
        assert!(!due(&annex, 10_000), "a non-transient cause waits for a human");
    }
}
