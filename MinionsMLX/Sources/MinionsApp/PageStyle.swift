import SwiftUI

/// One page template for every sidebar page (ui-hig-pass, Apple HIG "Layout" and "Toolbars"):
/// - The window title names the page: `RootView` sets it once from `Screen.title`; pages don't.
/// - Page-wide actions (Check Again, Export…, Verify Chain) go in the toolbar, not the content.
/// - Every page fills the detail pane from the leading edge (D-126, user 5 Dec): reading pages
///   (Setup, Help), lists, tables and maps. Grouped `Form`s are the exception macOS imposes
///   (rows no wider than ~700 pt): leading-aligned, and editors go two-column from 920 pt.
/// - Detail editors with a lot of content use `AdaptiveForm`: macOS's grouped `Form` stops at
///   about 700 pt and centres itself, so a wide pane gets two forms side by side instead.
/// - UAT 2 Dec (14-inch MacBook Pro): an editor's actions (Save, Delete, Start) are pinned in a
///   bar under its scrolling content (`pinnedActions`, `AdaptiveForm(actions:)`), never the last
///   row of a long form, so they stay on screen however short the window is.
/// - Empty states are `ContentUnavailableView`s: "No Things" for an empty list, "Select a
///   Thing" for an empty detail, Title Case, with one sentence saying how to get one.
enum PageMetrics {
    // D-126 (user 5 Dec: "some are capped, some fill the whole right side"): pages fill the
    // pane, except that macOS draws a grouped Form's rows no wider than ~700 pt (content margins
    // don't change it), so forms sit at the leading edge and editors go two-column sooner.
    /// About the widest a grouped `Form` draws its rows (measured 26 Nov and 5 Dec: ~700 pt).
    static let formWidth: CGFloat = 740
    /// Pane width from which `AdaptiveForm` shows two columns (two forms of 460 pt or more), so a
    /// wide pane gets two columns rather than very long rows.
    static let twoColumnWidth: CGFloat = 920
    /// Padding around a reading page's column.
    static let pagePadding: CGFloat = 24
}

extension View {
    /// A reading page's column: the whole pane, padded (D-126).
    func readingColumn() -> some View {
        padding(PageMetrics.pagePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// A grouped form at the leading edge of its pane (UAT 26 Nov), never centred in it. macOS
    /// keeps its rows to ~700 pt whatever the frame (D-126).
    func formColumn() -> some View {
        frame(maxWidth: PageMetrics.formWidth)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// UAT 26 Nov: a grouped form that uses a wide pane. From `twoColumnWidth` up, `leading` and
/// `trailing` are two native grouped forms side by side (each up to the ~700 pt macOS draws);
/// narrower, they are one form at the leading edge, `leading` first.
struct AdaptiveForm<Leading: View, Trailing: View, Actions: View>: View {
    let leading: Leading
    let trailing: Trailing
    /// UAT 2 Dec: pinned under both columns (see `pinnedActions`); empty for none.
    let actions: Actions

    init(
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder actions: () -> Actions
    ) {
        self.leading = leading()
        self.trailing = trailing()
        self.actions = actions()
    }

    var body: some View {
        if Actions.self == EmptyView.self {
            columns
        } else {
            columns.pinnedActions { actions }
        }
    }

    private var columns: some View {
        ViewThatFits(in: .horizontal) {
            // Each form no wider than the style draws it, both at the leading edge, so a very
            // wide pane doesn't spread them apart.
            HStack(alignment: .top, spacing: 0) {
                Form { leading }.formStyle(.grouped).frame(maxWidth: PageMetrics.formWidth)
                Form { trailing }.formStyle(.grouped).frame(maxWidth: PageMetrics.formWidth)
            }
            // An explicit ideal width: ViewThatFits measures it, and the forms' own ideal is wider.
            .frame(
                minWidth: PageMetrics.twoColumnWidth,
                idealWidth: PageMetrics.twoColumnWidth,
                maxWidth: .infinity,
                alignment: .leading
            )
            Form {
                leading
                trailing
            }
            .formStyle(.grouped)
            .formColumn()
        }
    }
}

extension AdaptiveForm where Actions == EmptyView {
    init(@ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing) {
        self.init(leading: leading, trailing: trailing, actions: { EmptyView() })
    }
}

extension View {
    /// UAT 2 Dec (14-inch MacBook Pro): `actions` in a bar pinned under this view's scrolling
    /// content, on the window's bar material with a divider above, as Mail and Settings do. The
    /// content scrolls behind it; the actions never leave the screen.
    /// With `shown` false there is no bar at all.
    func pinnedActions<Actions: View>(shown: Bool = true, @ViewBuilder _ actions: () -> Actions) -> some View
    {
        let actions = actions()
        return safeAreaInset(edge: .bottom, spacing: 0) {
            if shown {
                PinnedActionBar(actions: actions)
            }
        }
    }
}

private struct PinnedActionBar<Actions: View>: View {
    let actions: Actions

    var body: some View {
        ActionBar { actions }
            .tweakTag("page.actions")
    }
}

/// UI pass 5 Dec (user: "Add Agent / Add Team look different to the Delete / Save bars"): the one
/// bar under a list (New Agent, Add Team, New Task…) and under an editor (Delete…, Save, Start).
/// Same height, material, divider, padding and button style everywhere, so a list's bar and the
/// editor's bar beside it line up as one strip along the bottom of the page.
struct ActionBar<Content: View>: View {
    /// Tall enough for a regular bordered button with room above and below.
    static var height: CGFloat { 44 }
    let content: Content

    init(@ViewBuilder _ content: () -> Content) { self.content = content() }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .center, spacing: 8) { content }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 12)
                .frame(
                    maxWidth: .infinity,
                    minHeight: Self.height,
                    maxHeight: Self.height,
                    alignment: .leading
                )
        }
        .background(.bar)
    }
}
