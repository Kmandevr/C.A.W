### Changed
- **Lighter when nothing plays:** a project with many tracks costs far less while it plays nothing or its tracks have fallen silent, and the engine's background threads wake far less often while stopped. On a test machine, the engine did 60–69 % less work with 16 and 64 silent tracks, and its threads woke about 28 times a second instead of 400. Everything sounds exactly as before.
