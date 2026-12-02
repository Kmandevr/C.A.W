### Changed
- **Editing a track that plays ahead keeps it ahead:** turning an effect's or instrument's knob, switching a device off or changing its automation no longer brings the whole track back onto the audio thread.
  - Only the device you change and those after it run again, from where they had got to; the instrument and the devices before it keep their head start, and nothing is rendered twice.
  - While a device's page is open, or a finger is on the track's effects, its changes are heard within a few hundredths of a second.
