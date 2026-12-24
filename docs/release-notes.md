Runs on Intel Macs.

## Install

```bash
brew install --cask anisselbd/tap/upkeepy
```

Already installed? `brew upgrade --cask upkeepy`. Requires macOS 14 or later, on
Apple silicon or Intel.

## Fix

Previous versions were built for Apple silicon only, and could not be opened on
an Intel Mac. UpKeepy is now a universal app. Nothing changes on Apple silicon.

## Previously, in 1.1.3

UpKeepy finds npm and gem wherever your terminal finds them: Homebrew, nvm, fnm,
Volta, asdf, mise and rbenv. Every Node on your Mac is checked, and the app says
so when something could not be checked.
