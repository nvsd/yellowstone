# Open Games launcher

Native desktop client written in Blood with the `ui` library (Win32 + Direct3D 12 on Windows, Metal on macOS).
It is a separate workspace, so the streaming host and Mac client in the repository root are unaffected.

```sh
cd apps/launcher
blood test
blood run launcher.main
```

- `ui/src/theme.blood`: design tokens (light and dark) and shared styles.
- `ui/src/icons.blood`: line icons drawn as strokes.
- `ui/src/engine.blood`: the interface the views read, with the seven install states and a sample catalog. The engine replaces `Engine.demo()`.
- `ui/src/state.blood`, `shell.blood`, `views.blood`: messages, window frame and pages.

Status: first scaffold, written without a compiler available. Not yet compiled.
