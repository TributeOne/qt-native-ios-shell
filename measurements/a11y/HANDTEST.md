# VoiceOver hand test (NativeShell, iPhone)

Start (log live in `measurements/a11y/handtest.log`; turn VoiceOver on first). `D` is your
device identifier (`xcrun devicectl list devices`), the bundle ID the one you built with:

```sh
D=<device id>
xcrun devicectl device process launch --device $D --console --terminate-existing \
  com.example.nativeshell --chrome=native --mode=off --a11y-log 2>&1 | tee measurements/a11y/handtest.log
```

Every focus change is logged as `a11y focus: <Qt|UIKit> <group> "<label>" traits=…`.

1. Start at the top left with one finger and swipe right. Expected: "Home, heading", then
   "Song 1, Artist 1, Album 1, button", … the rows from top to bottom, the pills
   ("Blur: Off, button" …), then "Song 1, Artist 1, button", "Play" or "Pause", "Next" in the
   player bar, then the tabs Home, Radio, Library, Search.
2. Double-tap "Song 4…". Expected: the detail page opens; after about 0.5 s the focus is on
   "Song 4, heading". Swipe left once: the back button (note its label).
3. Two-finger Z (escape). Expected: back to the list, focus on "Home". Then open song 4 again
   and double-tap the native back button: also back.
4. On a row, swipe up with three fingers. Expected: the list moves one page on, announcement
   "Rows 9 to 16 of 400", focus on "Song 9…". (If it moves up instead: note the direction.)
   Then swipe with one finger past the last visible row: the list follows.
5. Double-tap the player bar "Song …, Artist …". Expected: the player opens and only the
   player's content is reachable ("Close", title, artist, "Position", "Previous",
   "Play/Pause", "Next", "Volume", queue); two-finger Z closes it, focus back on the player bar.

Extra (no touches): with VoiceOver on, start once with `--a11y-audit --a11y-log` instead of
`--a11y-log`. UIKit's accessibility is then loaded and the four otherwise skipped checks
(back button, tab bar) run as well (`a11y-audit: done …`, ends by itself).
