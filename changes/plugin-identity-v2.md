### Changed
- **Plug-in trust covers a plug-in's own libraries:** your Isolated or Trusted choice for a CLAP, VST3 or LV2 plug-in now also covers the libraries that ship inside it, so a plug-in whose library is swapped asks for your choice again.
  - Each plug-in you already chose for asks once more, the first time it loads after this update.
  - A plug-in's files are opened in a way that a folder replaced by a link can't lead outside it.
