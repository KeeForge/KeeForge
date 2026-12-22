# SearchAndTags Views

**Scope:** search results, the tag browser, and the content of the macOS menu-bar quick-search panel. Folder-wide UI rules are in `../AGENTS.md`.

## Ownership

- `SearchView` and `TagEntriesView` compile only on iOS and render `../Entry/EntryListView.swift`. On macOS search results and the tag browser are modes of the AppKit entry list (`../../../KeeForgeMac/App/MacEntryListViewController.swift`).
- Search never has a screen of its own: it is a branch of `GroupListView` on iOS. The tag browser is a pushed screen on iOS.
- `TagAccessibility` is the shared per-tag identifier suffix for every tag control in the app.
- `MacQuickSearchView` leaves arrow keys, ⌃P / ⌃N and Return to the panel's key monitor in `../../Services/AppSupport/MacQuickAccessController.swift`, so the field keeps focus while the selection moves.

## Invariants

- Search results and tag entries share the session's bulk selection. An inline list leaves the selection bar to its host; a pushed tag list hosts its own bar.
- Wherever one of these screens renders inline, it passes `onRequestDeletion` through to its list so the confirmation is raised to the container's host (the one-alert rule in `../AGENTS.md`). Where it is pushed (the iOS tag browser), the closure stays nil and the list hosts its own alert.
- On iOS the pushed tag browser carries Lock (`lock.button`, the shared `DatabaseLockButton`) and the entry count as its subtitle, like the group screens.
- `TagEntriesView` derives its entries from the view model on every render, never from a push-time snapshot, so a tag whose last carrier is edited away shows the empty state.
- Tag chips on entry detail are `Button`s in every shell, never `NavigationLink`s (the one-link-per-row rule in `../AGENTS.md`). `TagBrowserUITests` asserts which tag opens.
- Container and row identifiers (`search.results`, `tag-entries.list`, `search.entry.navlink`, `search.no-results`, `search.results.count`) are the same on both platforms although the lists differ.
- Case-variant tags (`Work`, `work`) share one identifier suffix. A test that must tell them apart enumerates matches instead of taking `firstMatch`.
- `quick-search.panel` is set on the panel window, not on this view's root, where it would replace every inner identifier.
- On macOS the database window's observer sets the search or tag context as its subtitle; the window title belongs to the database.

## Tests

- Search-results row actions: `SearchResultsDeleteUITests` / `SearchResultsMoveUITests`, in `EntryEditUITests.swift`. The Mac list's search and tag modes: `MacEntryListModelTests`. The panel keys and a kept search coming back selected: `MacQuickAccessControllerTests`.

## See also

- `../AGENTS.md`, `../Entry/AGENTS.md`, `../Group/AGENTS.md`
- `../../ViewModels/AGENTS.md`: search corpus, tag index, `DatabaseRoute`
