// ============================================================================
// Module:       strobe_diag::window_order
// Description:  Which of two windows is in front, as Windows orders them.
//
// Dependencies: crate::native (Windows)
// ============================================================================

//! Which of two windows is in front (D1373).
//!
//! The app slows its control window while the fullscreen output covers it,
//! and focus does not say whether it does (D290). Windows keeps the order;
//! [`is_above`] walks it. Each step is one cheap call, but the walk is for
//! events and slow timers, not for every frame.

/// The most windows walked. The order can change during a walk, so a walk
/// that long has gone wrong and says nothing.
#[cfg(any(windows, test))]
const MOST: usize = 10_000;

/// Whether the window `upper` is in front of `lower`, both Win32 handles.
/// `None` where the system does not say: anywhere but Windows.
#[must_use]
pub fn is_above(upper: isize, lower: isize) -> Option<bool> {
    #[cfg(windows)]
    {
        walk(upper, lower, crate::native::window_in_front_of)
    }
    #[cfg(not(windows))]
    {
        let _handles = (upper, lower);
        None
    }
}

/// Looks for `upper` from `lower` towards the front, a window at a time.
#[cfg(any(windows, test))]
fn walk(upper: isize, lower: isize, in_front_of: impl Fn(isize) -> Option<isize>) -> Option<bool> {
    let mut at = lower;
    for _ in 0..MOST {
        match in_front_of(at) {
            None => return Some(false),
            Some(window) if window == upper => return Some(true),
            Some(window) => at = window,
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Windows 1 to 5, 1 in front.
    fn stack(window: isize) -> Option<isize> {
        (window > 1).then(|| window - 1)
    }

    #[test]
    fn the_window_nearer_the_front_is_above() {
        assert_eq!(walk(2, 4, stack), Some(true), "two in front");
        assert_eq!(walk(3, 4, stack), Some(true), "just in front");
        assert_eq!(walk(4, 2, stack), Some(false), "behind");
        assert_eq!(
            walk(5, 1, stack),
            Some(false),
            "the frontmost has none above"
        );
    }

    #[test]
    fn an_order_that_never_ends_says_nothing() {
        assert_eq!(walk(9, 1, Some), None);
    }
}
