# Built-in themes

One JSON file per theme; the format is in the user guide (`docs/user/index.md`, "Make your own
theme") and `Sources/MinionsPresentation/ThemeFile.swift`. After adding or editing a file here:

```bash
swift run minions themes
```

That embeds the files into the app (`Sources/MinionsPresentation/BuiltInThemes.swift`) and
refuses a theme that doesn't read cleanly or fails the legibility checks; `Scripts/validate.sh`
runs it with `--check`. Native is defined in code (it means "system colours").
