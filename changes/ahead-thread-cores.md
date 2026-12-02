### Changed
- **Play-ahead's thread:** runs as an ordinary high-priority thread instead of copying the audio callback's scheduling, so the system can move it to a fast core when it is busy; the Benchmark's results show where it ran.
