Stops reporting gem and Ruby updates as done when they were not.

## Install

```bash
brew install --cask anisselbd/tap/upkeepy
```

Already installed? `brew upgrade --cask upkeepy`. Requires macOS 14 or later.

## Fix

When `brew upgrade ruby` installed Ruby but failed to link it, Homebrew's `gem`
disappeared and UpKeepy fell back to Apple's. Some gems then failed, and others
were counted as updated although `gem` had answered "Nothing to update".

- **Apple's system Ruby is never used**, for updates and uninstalls as well as
  checks. If it is the only one available, UpKeepy says so and runs nothing.
- **Gem updates are verified.** The installed version is read back afterwards,
  and a gem that did not reach the target version is reported as a failure, with
  both versions at the top of the log.
- **Homebrew link failures are explained.** The log now opens with the formula
  that was installed but not linked, the conflicting file, and the
  `brew link --overwrite` command to run. UpKeepy never runs it for you, since it
  overwrites files.
- Gem documentation is no longer generated during updates: it could crash even
  though the gem was installed correctly.

## Previously, in 1.1.1

The "Update all" summary keeps the log of every failed package, instead of only
their names.
