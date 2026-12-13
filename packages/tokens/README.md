# Design tokens

Colors, type, spacing and radius from the [design system](https://claude.ai/artifact/PNy3uJt34ttxxGyhdgDmDG), generated into a Swift `Theme` and CSS variables with [Style Dictionary](https://styledictionary.com).

| Path | What |
|---|---|
| `tokens/*.json` | The source, in the W3C design token format. Edit only these |
| `build.mjs` | Style Dictionary config and the Swift and CSS formats |
| `generated/Theme.swift` | `Theme`: `colors` (`dark`, plus unused `light`), `Spacing`, `Radius`, `Typography`. Imports SwiftUI only |
| `generated/tokens.css` | CSS variables on `:root` (dark), with light colors under `[data-theme="light"]` |

Tag is dark-first. A color's light value lives in `$extensions["tag.light"]`; colors without one use their dark value. Light is kept but not designed for the MVP.

## Commands

```sh
pnpm install
pnpm --filter @tag/tokens build   # regenerate generated/
pnpm --filter @tag/tokens check   # regenerate and fail if generated/ changed
```

The generated files are committed so Xcode and the web app use them without running Node.

## Names

| Token | Swift | CSS |
|---|---|---|
| `color.surface-raised` | `Theme.colors.surfaceRaised` | `var(--color-surface-raised)` |
| `space.4` | `Theme.Spacing.space4` | `var(--space-4)` |
| `radius.md` | `Theme.Radius.md` | `var(--radius-md)` |
| `text.body` | `Theme.Typography.body.font` | `font: var(--text-body)`, or `--text-body-size`, `-line-height`, `-weight` |
