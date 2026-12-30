# Highwater

The crossbar of the H rises like a waterline. Keep that gap open at every size.

## For Codex and Xcode

Import `macOS/Highwater.xcassets` into the Highwater app target. Set the App Icons Source to `AppIcon`. If the project already defines an AppIcon set, replace that set or choose a unique asset name. Avoid two sets with the same name.

| Surface | Asset | Use |
|---|---|---|
| Menu bar | `HighwaterMenu` | Default. Black template with transparent cut, drawn at 18 × 18 pt. |
| Warning | `HighwaterMenuWarning` | Small dot. 22 × 18 pt. |
| Critical | `HighwaterMenuCritical` | Exclamation mark. 22 × 18 pt. |
| Dock and Finder | `AppIcon` | Full set of ten 1× and 2× PNGs, 16 through 1024 px. |
| Standalone Mac icon | `macOS/Highwater.icns` | Alternative for projects using an icon file directly. |

Let macOS tint the menu images. Keep the artwork at its intrinsic size and center it in an equal-width slot where possible, so the status change does not move adjacent items. Set the accessibility label to the actual status, including the number of active issues.

```swift
MenuBarExtra {
    HighwaterPopover()
} label: {
    Image(menuAssetName)
        .renderingMode(.template)
        .accessibilityLabel(Text(statusDescription))
}
.menuBarExtraStyle(.window)
```

The names above are illustrative view and state bindings. Use the matching asset name from the table for each severity.

**Dock visibility.** The original MVP defaults to a menu bar accessory. Keep that default and offer a “Show in Dock” setting if users want the Dock icon visible while Highwater runs. Use the regular AppKit activation policy when enabled and accessory when disabled. Test activation, window focus and login launch on a Mac.

## Artwork

- `Logo/Highwater.svg` is the primary mark on light backgrounds. Use the Reverse version on dark surfaces. Use Mono for one-color work.
- `Logo/Highwater-Lockup.svg` pairs the symbol with the name. A reverse lockup is included. The letters are outlined, so they render without font installation. Allow at least one stem width of clear space. Use the symbol alone below about 130 px of lockup width.
- `Logo/HighwaterMenu*.svg` are optical drawings for the small templates. Their wider waterline survives downsampling. Use these for the menu bar, never the full Dock tile.
- `macOS/Highwater-Dock.svg` is a fully vector interpretation of the dimensional icon. The large PNGs use the original rendered artwork. Small sizes through 64 px use simplified artwork, with a pixel-aligned 16 px version.
- `macOS/Layers` contains two aligned foreground SVGs on matching 1024 px canvases for optional use in Icon Composer. Place both at native scale over Midnight. Let the system provide the background mask. These are separate source layers, not a compiled Icon Composer project.

## Color and type

| Color | sRGB | Role |
|---|---|---|
| Midnight | `#061739` | Primary ink and dark surfaces |
| Current | `#0875F5` | Water on light backgrounds |
| Aqua | `#1CDAF2` | Water on dark backgrounds |
| Ice | `#F3F8FF` | Light surfaces and reverse lettering |

The wordmark is based on Manrope Bold with tightened tracking and a rounded square dot. Use the outlined artwork as supplied. For the application use the native macOS system typeface, with tabular figures for changing measurements. Use system warning and critical colors in the UI. Always pair color with a symbol or label.

The preview is a design mockup. Verify template contrast, spacing, status changes and Dock rendering in both macOS appearances on a real Mac.
