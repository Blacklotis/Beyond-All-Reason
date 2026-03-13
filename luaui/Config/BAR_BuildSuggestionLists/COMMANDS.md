# Build Suggestion List CLI Commands

Authoritative command reference for:
- `data/LuaUI/Widgets/gui_build_suggestion_list.lua`

Maintenance rule:
- When command parsing or `widgetHandler:AddAction(...)` changes, update this file in the same change.

## Main command

`/luaui buildsuggest`
- Shows help (same as `help`).

`/luaui buildsuggest help`
- Shows help.

`/luaui buildsuggest add <unit> <MM:SS|seconds>`
- Adds a custom timed suggestion to the active profile.
- Rejected if active profile is `none` (reactive-only mode).
- Example: `/luaui buildsuggest add armmex 01:20`

`/luaui buildsuggest fontsize <scale>`
- Sets UI font scale.
- Clamped to `0.75` through `2.00`.
- Example: `/luaui buildsuggest fontsize 1.25`

`/luaui buildsuggest profiles`
- Lists discovered profiles and active selection.

`/luaui buildsuggest profile <name|none>`
- Selects profile by filename (without extension).
- `none` disables planned profile items and leaves reactive suggestions only.
- Example: `/luaui buildsuggest profile tech`

`/luaui buildsuggest list`
- Prints pending suggestions to chat/log.

`/luaui buildsuggest clearcustom`
- Clears custom-added suggestions for the active profile.
- If active profile is `none`, clears all stored custom suggestions.

`/luaui buildsuggest reset`
- Clears all stored custom suggestions for all profiles.

## Argument details

`<unit>`:
- Accepts UnitDef names (`armlab`, `corlab`, `leglab`, `armmex`) and known aliases like `botlab`.
- Also resolves many human-readable unit names.

`<MM:SS|seconds>`:
- Examples: `75`, `01:15`, `10:00`.

`<name|none>`:
- `<name>` comes from files in `data/LuaUI/Config/BAR_BuildSuggestionLists/` (`.json` and legacy `.lua`).
- `none` means reactive-only mode.

## Reactive note

Reactive suggestions are added automatically from:
- built-in overflow detection
- profile-defined `reactiveTriggers` in JSON profiles
