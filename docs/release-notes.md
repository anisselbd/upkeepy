Finds npm and gem wherever your terminal finds them.

## Install

```bash
brew install --cask anisselbd/tap/upkeepy
```

Already installed? `brew upgrade --cask upkeepy`. Requires macOS 14 or later.

## Fix

UpKeepy only looked for npm in a few fixed folders. If your Node came from nvm,
fnm, Volta, asdf or mise, its global packages were never checked, and the app
said everything was up to date.

- **UpKeepy now looks where your terminal looks**, with zsh, bash and fish. The
  same goes for `gem` with rbenv, asdf and mise.
- **Every Node on your Mac is checked.** When there are several, each package
  shows where it comes from, and is updated by the npm that installed it.
- **Volta packages are supported**, including updates and uninstalls.
- **No more false "up to date".** If npm is missing, broken or offline, UpKeepy
  says so.
- Apple's system Ruby is still never touched, even when rbenv or asdf points to it.
- `npm` and `corepack` themselves are only offered for Homebrew's Node. Elsewhere
  they follow the version of Node, and the latest npm can break an older one.

## Previously, in 1.1.2

Gem and Ruby updates are no longer reported as done when they were not.
