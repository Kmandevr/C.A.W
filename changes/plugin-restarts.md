### Fixed
- **Plug-ins that restart themselves:** a CLAP or VST3 plug-in that asks to be restarted (a new latency, changed inputs and outputs, or a reload) is now restarted while the song plays, keeping its settings, and its new delay is compensated.
  - The track plays dry for the few blocks it takes. A plug-in that keeps asking (more than 8 times in 10 s), or whose new inputs or outputs C.A.W can't play, is taken out and the track plays dry.
