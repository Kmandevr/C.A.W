### Changed
- **Heavy songs on a phone's slow cores:** when Android runs the audio on one of the phone's small, slow cores and a song is heavy for it, the engine now hands the mix to a helper thread on a fast core and checks that this pays, going back on its own when it doesn't, when the audio moves to a fast core, or when the song gets light again. One heavy instrument on a track gets this help too. The sound is the same, bit for bit.
  - The Benchmark shows how often it ran (`offload_pct`, and `offload` under the audio threads), and its pool share no longer reads 200 %.
