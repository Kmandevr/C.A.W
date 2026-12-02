### Changed
- **Play-ahead for routed and modulated tracks:** folder buses, nested folders, tracks that receive sends, effects keyed by another track and tracks moved by LFOs and other tempo-driven modulators now render ahead too, with everything that feeds them, and sound exactly as live.
  - A mute, fader or send move on a track feeding a folder or a send is heard at once, as before.
  - Song-locked modulators now keep the same phase however the audio is buffered (a tiny shift at loop ends).
  - A track you are touching keeps what it feeds live, as before.
  - The Benchmark's live steps now report how many tracks played ahead (they always said none) and why each other track stayed live.
