### Changed
- **AI helper tools:** an AI can check a narrow EQ move and try ideas while you host live.
  - Before-and-after measures can use third-octave bands, or a narrow band around one frequency.
  - While you host a live session, the AI can keep a snapshot of the song and bring it back later; your guests see that as ordinary edits.
  - Several edits in one go accept the names AIs reach for first, say the shape they expect when it's wrong, and skip a value that is already set instead of failing.
  - A sidechain key is taken in the form a device shows it.
  - Auditioning a sound takes note names such as A4, and pointing you at a spot says when the song was already playing.

### Fixed
- **AI mix tools while you play:** a track with notes that measures as silent is rendered once more before it is called silent, and a render plays automation you are writing as saved; a track that really is silent is named as muted, soloed out or at fader 0.
- **AI device reads:** an AI reading a device sees every value it set, including ones equal to the default, so a batch of settings no longer looks like only the first one landed.
