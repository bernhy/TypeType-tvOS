# Multilingual localization in TypeType-tvOS

TypeType-tvOS uses Apple's current standard localization format: one String Catalog (TypeTypeTV/Localizable.xcstrings).
Source language is German (de). English (en), French (fr) and Spanish (es) are maintained alongside German for every catalog entry. More languages require no Swift switch statements.

## Add another language

1. Open TypeTypeTV/Localizable.xcstrings in Xcode's String Catalog editor.
2. Click + and choose any language or regional variant such as it, nl, pt-BR or ja.
3. Translate each semantic key and keep variable placeholders (%@ and %d) intact. Use plural variants for languages that need them.
4. Build the tvOS app. The compiled localization becomes available automatically in the in-app language picker; the list is read from Bundle.main.localizations.
5. Run python3 scripts/check_localizations.py and inspect the screenshots produced by GitHub Actions for text clipping and directional-focus issues.

Xcode can also Export Localizations and Import Localizations for translators working with XLIFF / .xcloc packages. The checked-in String Catalog remains the source of truth.

## Conventions

- Do not embed human-language UI copy in production Swift files. Use semantic keys such as home.recommendations or error.serverAddress.
- For SwiftUI controls use Text("home.recommendations"), Label("nav.home", systemImage: "house"), etc. The locale environment performs the lookup.
- For non-view values, errors and interpolated strings, use TVL10n.value("error.serverAddress") or TVL10n.formatted("common.videoCount", count).
- Settings descriptions describe the effect of enabling or disabling a switch explicitly, even when the server stores an inverted `hide*` or `disable*` flag. Explain selection effects, scope (account or device), and what remains unchanged. Keep helper text concise and non-interactive so the settings focus order remains intact.
- User-provided video names, channel names and URLs are not translated.
- Codec names, protocol tokens, HTTP status codes, file names and units remain literal technical tokens.
- A new language requires an app rebuild, not an update to the TypeType server.
- German is the source and fallback language. The default System option follows the Apple TV language setting.
- Missing translations may fall back to German at runtime, but CI rejects missing, empty or unfinished translations for maintained languages. Human review and plural rules are still important.

## Continue-watching terminology

- On Home, the semantic key `home.continueWatching` displays **"Ansehen fortsetzen"** in German; English, French and Spanish equivalents are maintained in the same String Catalog. `home.continueWatchingEmpty` describes an empty *resume* rail, not an empty server history.
- `settings.remoteContinue` and `settings.explain.continueWatching` refer to the same server-backed visibility preference. They must explain that only started, unfinished videos with saved playback positions appear, while the full History stays in Library and is never erased by hiding this rail.
- German labels and all other translations are checked by `scripts/check_localizations.py`, but live tvOS visual/focus checks remain advisable for long translated strings.

## Verification

CI validates complete translations for all maintained catalog languages, translation states, positional printf arguments and semantic keys referenced across the app, shared code and Top Shelf extension. The checker reports unreferenced literal-key candidates for manual review; use `python3 scripts/check_localizations.py --strict-unused` to make that report fail the check. Keep technical focus IDs separate from localization keys and prefer explicit keys for known server categories (such as SponsorBlock). A static scan cannot prove a dynamically constructed key is unused. The tvOS Simulator UI tests include English Settings, French Home and Spanish Search snapshots.
Test on a real Apple TV for long labels, focus behavior, accessibility, date/number formatting, and right-to-left languages when they are added.
