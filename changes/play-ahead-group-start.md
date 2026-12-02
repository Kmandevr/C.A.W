### Fixed
- **Play-ahead after a jump, Play or an edit:** when a group of tracks starts playing ahead again it no longer costs the audio thread twice its usual work for a moment, which could crackle on a phone's slower cores.
  - On phones, groups of tracks may play ahead again more readily after a jump or Play.
