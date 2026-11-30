# Contributing to BetterTune

Thank you for your interest in contributing to BetterTune. BetterTune is a fork of
[FineTune](https://github.com/ronitsingh10/FineTune); fixes that also apply to upstream are
welcome there too.

## Building from Source

You need Xcode 26 on macOS 26.

1. Clone the repository:
   ```bash
   git clone https://github.com/studio-baeks/BetterTune.git
   cd BetterTune
   ```

2. Open in Xcode (the project and module keep the name FineTune to stay close to upstream):
   ```bash
   open FineTune.xcodeproj
   ```

3. Sign your builds with a stable certificate. An ad-hoc signature changes on every build, so
   macOS asks for the audio capture permission again each time. Any certificate works,
   including a free Apple Development one or a self-signed code signing certificate from
   Keychain Access. In Xcode, select the FineTune target, then Signing & Capabilities.

4. Build and run (Cmd+R)

From the command line, with no certificate at all:

```bash
xcodebuild -project FineTune.xcodeproj -scheme FineTune -configuration Debug \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
```

Run the tests with the same flags and `test -only-testing:FineTuneTests` instead of `build`.

Releases are made by the maintainers with `scripts/release.sh`; see [docs/release.md](docs/release.md).

## Submitting Issues

- Check existing issues before creating a new one
- Include macOS version and steps to reproduce
- For audio issues, include which apps were playing audio

## Pull Requests

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/my-feature`)
3. Make your changes
4. Test with multiple audio sources and output devices
5. Commit your changes
6. Push to your fork and open a pull request

## Code Style

- Follow existing patterns in the codebase
- Use `@Observable` and `@MainActor` for state management
- Audio callback code must be real-time safe (no allocations, locks, or ObjC)
- Views: props first, callbacks for mutations, `@State` only for local UI state

## Audio Callback Guidelines

Code running in `processAudio()` must be real-time safe:

- No memory allocations (`malloc`, `new`, `Array.append`)
- No locks (`NSLock`, `DispatchSemaphore`, `os_unfair_lock`)
- No Objective-C messaging
- No file I/O or logging
- No Swift `print()` statements

## Testing

Before submitting:
- Test with 2+ output devices
- Test device hot-plug (disconnect during playback)
- Test with 5+ apps playing audio simultaneously
