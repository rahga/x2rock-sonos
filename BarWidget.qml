import QtQuick
import Quickshell.Io
import Quickshell.Services.Mpris
import qs.Ui
import qs.Commons

// Sonos rooms in the bar, one row per room in the popup.
//
// Everything shown here is event-driven off the x2rock daemon's per-room MPRIS
// players (org.mpris.MediaPlayer2.x2rock-<room>) - nothing polls. Transport and
// the volume slider talk MPRIS directly; only the scroll gesture shells out to
// `x2rock vol +N -r <room>`, because a scroll is a stateless control and Sonos
// wants those as *relative* changes, which MPRIS cannot express.
//
// When the daemon is not running there are no players and the widget hides.
//
// **Every `Text` here is `textFormat: Text.PlainText`.** Titles, artists,
// station names and search results come from remote music services, and Qt's
// default `AutoText` renders anything that looks like markup as rich text - a
// title could restyle the row or load an external image into the shell. Give
// a new `Text` the same line, even one that only ever shows a glyph, so this
// stays checkable as "all of them".
BarWidget {
  id: root
  moduleName: "x2rock.sonos"

  readonly property var rooms: {
    var players = Mpris.players ? Mpris.players.values : []
    var found = []
    for (var i = 0; i < players.length; i++) {
      var p = players[i]
      // The daemon's own test (mpris.rs `is_ours`): the stem, then nothing or a
      // dash - a room with no ASCII in its name is the bare `x2rock`.
      var name = String(p && p.dbusName || "")
      var stem = "org.mpris.MediaPlayer2.x2rock"
      if (name.indexOf(stem) === 0 && (name.length === stem.length || name.charAt(stem.length) === "-"))
        found.push(p)
    }
    found.sort(function(a, b) {
      return String(a.identity || "").localeCompare(String(b.identity || ""))
    })
    return found
  }

  // The room the pill shows and scroll adjusts: last interacted with, else the
  // first one playing, else the first.
  property string focusedName: ""
  readonly property var focused: {
    for (var i = 0; i < rooms.length; i++)
      if (rooms[i].identity === focusedName) return rooms[i]
    for (var j = 0; j < rooms.length; j++)
      if (rooms[j].isPlaying) return rooms[j]
    return rooms.length > 0 ? rooms[0] : null
  }

  property bool popupOpen: false
  // Nothing pushes night sound or speech enhancement, so they are re-read when
  // the popup opens - see refreshSoundbar.
  onPopupOpenChanged: if (popupOpen) {
    root.refreshSoundbar()
    root.retryFailedArt()
  }
  // Only the rooms popup. The picker, the queue and the grouping panel are
  // separate surfaces with owners of their own, because a shared one would
  // have each closing the other: a KeyboardPanel dismisses by calling
  // owner.close().
  function close() { popupOpen = false }
  function toggle() { popupOpen = !popupOpen }

  // What the bar looks for before it will summon a widget: `open()`, `close()`
  // and an `opened` property, all three or none (Bar.findPanelWidget). With
  // them a keybinding or `omarchy-shell shell summon x2rock.sonos` opens the
  // rooms popup exactly as a click on the pill does.
  readonly property bool opened: popupOpen
  function open() { popupOpen = true }

  // The bar reads this next to `opened` to coordinate the close when someone
  // switches straight from this popout to another widget's. x2rock drives no
  // such transition itself - each KeyboardPanel below manages its own focus and
  // dismissal - so it is always false. Declaring it also gives the base
  // KeyboardPanel a defined property to read off its `owner` (it evaluates
  // `!!(owner.popoutSwitchClosing)`) instead of an undefined one.
  readonly property bool popoutSwitchClosing: false
  function closeForPopoutSwitch() { close() }

  // Favorites are the one thing here that MPRIS cannot carry - it has no notion
  // of them, and Quickshell's Mpris does not implement the optional Playlists
  // interface either - so they come from the CLI instead. Fetched only when the
  // picker is first opened, never on a timer: the widget still does not poll.
  property var favorites: []
  property bool favoritesLoaded: false
  property string favoritesStatus: ""

  // x2rock's own saved items, as distinct from the household's favorites: an
  // id kept from something that played once, so it can be started again without
  // the service search that most services will not allow. Same JSON shape as
  // favorites, deliberately, so the picker concatenates rather than translates.
  property var bookmarks: []
  property bool bookmarksLoaded: false

  // What the household played lately, from `x2rock recent --json` - the Sonos
  // app's "Recently played", whichever controller played it. The favorites
  // shape again; `id` is what `x2rock replay` takes back.
  property var recent: []
  /// The queue panel's cursor, over the rows as listed. -1 until the first
  /// list arrives and puts it on whatever is playing.
  property int queueIndex: -1

  /// The room the picker is choosing for; empty when the picker is closed.
  property string pickingFor: ""
  // One service's whole answer, grouped by category - the second surface of the
  // mobile model. Its own state rather than a browse frame: a frame holds a
  // container path, and this holds search results, which go back to the merged
  // list rather than one level up a tree.
  property string serviceResultsFor: ""
  property var serviceResults: []
  property string serviceResultsStatus: ""
  /// How far each category has been opened: absent is the short list, `"page"`
  /// is `searchCategoryCount` of them, `"all"` is everything fetched. Emptied
  /// whenever a drill-in opens or closes, because it describes this look at this
  /// service and nothing longer.
  property var categoryState: ({})
  /// The `--count` the rows **on screen** were fetched with, so **Show all**
  /// knows whether it must fetch deeper or merely reveal what is already here.
  /// Set when rows arrive, never when they are asked for: a failed deeper fetch
  /// that had already claimed the depth would make every other category's
  /// "Show all" quietly do nothing, showing the shallow rows as the whole set.
  property int serviceResultsDepth: 0
  /// What the fetch in flight asked for, and which category asked. Both are
  /// promoted by `onStreamFinished` and dropped on failure, so a heading that
  /// could not be filled still offers to try again.
  property int pendingDepth: 0
  property string pendingAll: ""
  property string filterText: ""
  property int selectedIndex: 0

  // Searching a music service, which is the one thing here that leaves the LAN
  // - and it does so in a Process of its own, never in the daemon, so a slow or
  // unreachable service cannot delay a single control. See "Rule: talking to a
  // service never enters the daemon" in docs/architecture.md.
  property var searchResults: []
  property string searchStatus: ""
  /// The term `searchResults` are answers to. Results are only shown while the
  /// typed text still matches it, so editing the query cannot leave stale hits
  /// sitting under a different word.
  property string searchedTerm: ""
  /// The term in flight, kept because the field can be edited while the
  /// subprocess runs and the reply belongs to what was asked, not to what is
  /// typed now.
  property string pendingTerm: ""

  // The services this machine holds a linked account for, read from
  // `x2rock accounts --here --json`. That command reads local files - no
  // player, no service, no daemon - so it is the cheapest question the picker
  // asks. `--here` keeps it to the households seen on this network, so a
  // laptop at home does not offer the office's services.
  // Feeds the default `browseServices`; see the binding below for why.
  property var linkedServices: []

  // Every service the *household* can reach, which is a different set from the
  // accounts this machine has linked and the one someone means after adding a
  // service in the Sonos app. Read only when `browseServices` asks for it.
  property var householdServices: []

  // Walking a service's containers. A stack rather than a current-id, because
  // the useful gesture is "back where I came from" and only the path knows
  // where that is. Empty means the picker is at home, showing favorites.
  //
  // Each frame is { service, id, title, kind }. The first frame's id is "root",
  // which is where every service starts. `kind` is set only when the frame is an
  // album or a playlist the queue takes whole (`playsWhole`), and is what lets a
  // song chosen inside it play on into the rest.
  property var browseStack: []
  property var browseItems: []
  property string browseStatus: ""
  /// The frame `browseItems` answers. A reply that arrives after someone has
  /// already gone back belongs to a container nobody is looking at, and showing
  /// it would silently move them somewhere they did not ask to be.
  property string browseAnsweredFor: ""
  /// The frame the fetch in flight was launched for. Moving on while it runs
  /// cannot start another, so its reply is dropped and the finishing run
  /// fetches the frame now open - see `resyncBrowse`.
  property string browseAskedFor: ""
  /// Whether this x2rock has `play-item --track`, which 0.2.0 does not. Without
  /// it a song past the first plays alone, as it did before the flag existed.
  property bool canStartAtTrack: false
  /// Whether it has `--no-wait`, and `--song` and `--song-title` with it. Without
  /// the first a play is waited for, and the next pick refused, until it is heard.
  property bool canSkipWait: false
  /// The room whose last pick x2rock could not play at all, and what to say there
  /// for a few seconds. The picker has closed by then, and the room itself never
  /// heard of it.
  property string playFailedIn: ""
  property string playFailedText: ""

  readonly property bool browsing: browseStack.length > 0
  readonly property var browseFrame: browsing ? browseStack[browseStack.length - 1] : null

  /// The services index is a frame like any other, so "up" and the back stack
  /// need no special case. What tells it apart is that it names no service,
  /// which is also what keeps `fetchBrowse` from asking the CLI about it: its
  /// rows are in hand before it opens.
  readonly property string servicesFrameId: "services"
  readonly property bool browsingIndex: browsing && browseFrame
                                        && browseFrame.service === ""
                                        && browseFrame.id === servicesFrameId
  /// Recently played is a frame too, for the same reasons as the index: "up"
  /// and the back stack already work, and it answers itself from `recent`.
  readonly property string recentFrameId: "recent"
  readonly property bool browsingRecent: browsing && browseFrame
                                         && browseFrame.service === ""
                                         && browseFrame.id === recentFrameId

  /// What can be played again, filtered like favorites. An item from a service
  /// this machine holds no account for is `playable: false` and left out: the
  /// CLI has already decided it cannot play it, and a row that only fails is a
  /// dead end. `!== false` keeps rows from a CLI that sent no such field.
  readonly property var shownRecent: {
    var needle = filterText.toLowerCase().trim()
    var found = []
    for (var i = 0; i < recent.length; i++) {
      var r = recent[i]
      if (r.playable === false) continue
      var name = String(r.name || "").toLowerCase()
      var service = String(r.service || "").toLowerCase()
      if (needle === "" || name.indexOf(needle) !== -1 || service.indexOf(needle) !== -1)
        found.push(r)
    }
    return found
  }

  /// Services that can be linked and are not. Fetched from `link --json`,
  /// which is the only listing that shows a service with no token - `browse`
  /// and `search` both filter to what this machine can already reach.
  property var linkableServices: []

  /// The same local filter, over the linkable ones.
  readonly property var shownLinkable: {
    var needle = filterText.toLowerCase().trim()
    if (needle === "") return linkableServices
    var found = []
    for (var i = 0; i < linkableServices.length; i++)
      if (String(linkableServices[i]).toLowerCase().indexOf(needle) !== -1)
        found.push(linkableServices[i])
    return found
  }

  // The same local filter every other list here gets.
  readonly property var shownServices: {
    var needle = filterText.toLowerCase().trim()
    if (needle === "") return browseServices
    var found = []
    for (var i = 0; i < browseServices.length; i++)
      if (String(browseServices[i]).toLowerCase().indexOf(needle) !== -1)
        found.push(browseServices[i])
    return found
  }

  // The same local filter the favorites list gets, over whatever container is
  // open. No round trip: a container is already in hand, and typing must not
  // put a network call behind a keystroke.
  readonly property var shownBrowseItems: {
    var needle = filterText.toLowerCase().trim()
    if (needle === "") return browseItems
    var found = []
    for (var i = 0; i < browseItems.length; i++) {
      var it = browseItems[i]
      var name = String(it.name || "").toLowerCase()
      var by = String(it.description || "").toLowerCase()
      if (name.indexOf(needle) !== -1 || by.indexOf(needle) !== -1) found.push(it)
    }
    return found
  }

  // Name or service, so "sonos" finds the radio stations and "bed" finds the
  // bedtime mixes. There are dozens of these; scrolling to one is the fallback,
  // not the plan.
  readonly property var shownFavorites: {
    // Drop favorites the household can no longer play. A service removed in the
    // Sonos app leaves its favorites behind, greyed there. The CLI's `playable:
    // false` is its own inference, not a field the player sends: the favorite
    // carries neither a service nor a content type, which is what those shells
    // look like (checked 2026-09-13: hidden YouTube Music and TuneIn favorites
    // both failed to load). x2rock can neither delete nor re-add a favorite -
    // only the app can - so an unplayable one in the picker is a dead end with
    // no action behind it. `!== false` keeps anything an older CLI emitted
    // without the field, rather than hiding on uncertainty.
    var playable = []
    for (var p = 0; p < favorites.length; p++)
      if (favorites[p].playable !== false) playable.push(favorites[p])

    var needle = filterText.toLowerCase().trim()
    if (needle === "") return playable
    var found = []
    for (var i = 0; i < playable.length; i++) {
      var favorite = playable[i]
      var name = String(favorite.name || "").toLowerCase()
      var service = String(favorite.service || "").toLowerCase()
      if (name.indexOf(needle) !== -1 || service.indexOf(needle) !== -1)
        found.push(favorite)
    }
    return found
  }

  // Favorites and search hits in one list, because they answer the same
  // question - what should this room play - and a person filtering for
  // something they own should not have to decide in advance whether they own
  // it. The CLI emits both with the same field names, so this is a
  // concatenation rather than a translation.
  //
  // The search row is an *action*, not a result: nothing is sent until it is
  // chosen, or until typing stops for `searchDelay`. Searching on every
  // keystroke would put a network round trip behind typing, which is the
  // behaviour this widget exists to avoid - one request per pause is not that,
  // and the row stays visible while the pause is being waited out, so what is
  // about to happen is on screen and Enter still does it now.
  readonly property var pickerRows: {
    // One service's results own the whole list while they are open, for the same
    // reason a container does: mixing anything else in would make "back"
    // ambiguous. Checked first because this is not a browse frame.
    if (serviceResultsFor !== "") {
      var mine = [{ kind: "backToResults",
                    item: { name: strings.up.arg(searchLabel()), type: "", art_url: "" } }]
      // Not filtered by `filterText`, unlike every other list here, because that
      // box still holds the search term: filtering "garth brooks" over his own
      // results would hide "The Dance" for not repeating his name.
      if (serviceResults.length > 0) root.appendByCategory(mine, serviceResults)
      else if (serviceResultsStatus === "")
        mine.push({ kind: "note",
                    item: { name: noResultsLabel(), type: "", art_url: "" } })
      return mine
    }
    // Inside a container the list is that container and nothing else. Mixing
    // favorites into it would make "back" ambiguous and the count meaningless.
    if (browsing) {
      var out = [{
        kind: "up",
        item: {
          name: strings.up.arg(browseStack.length > 1
                               ? browseStack[browseStack.length - 2].title
                               : (browseFrame.service === "" ? strings.pickerHome
                                                             : browseFrame.service)),
          type: "",
          art_url: ""
        }
      }]
      if (root.browsingRecent) {
        var played = root.shownRecent
        for (var r = 0; r < played.length; r++)
          out.push({ kind: "recent", item: played[r] })
        if (played.length === 0)
          out.push({ kind: "note",
                     item: { name: root.recent.length > 0 ? strings.noMatch : strings.noRecent,
                             type: "", art_url: "" } })
        return out
      }
      // The index answers itself, so the guard below - which waits for a reply
      // - would never let its rows through.
      if (root.browsingIndex) {
        // What this list is, said once at the top.
        out.push({ kind: "note",
                   item: { name: strings.servicesHint, type: "", art_url: "" } })
        var svcs = root.shownServices
        for (var s = 0; s < svcs.length; s++)
          out.push({ kind: "browseService",
                     item: { name: svcs[s], type: "", art_url: "", service: svcs[s] } })
        // Then the ones that need an account. **This is the only surface where
        // a service with no token is visible at all** - every other listing
        // filters to what can already be reached, so an unlinked service is
        // otherwise impossible to find, let alone link.
        var offer = root.shownLinkable
        for (var l = 0; l < offer.length; l++)
          out.push({ kind: "linkService",
                     item: { name: offer[l], type: "", art_url: "", service: offer[l] } })
        if (svcs.length === 0 && offer.length === 0)
          out.push({ kind: "note",
                     item: { name: root.browseServices.length > 0
                                   ? strings.noMatch : strings.browseEmpty,
                             type: "", art_url: "" } })
        return out
      }

      // Only once the reply belongs to the container on screen. Until then the
      // status line says what is happening and the list stays honest.
      if (browseAnsweredFor === browseKey(browseFrame)) {
        var walk = shownBrowseItems
        for (var b = 0; b < walk.length; b++)
          out.push({ kind: walk[b].container ? "container" : "browseItem", item: walk[b] })
        if (walk.length === 0)
          out.push({ kind: "note", item: { name: browseItems.length > 0
                                                 ? strings.noMatch : strings.browseEmpty,
                                           type: "", art_url: "" } })
      }
      return out
    }

    var rows = []

    // The search goes first, offer and answers alike. Typing a term is a
    // statement about what this is for, and the row that acts on it should not
    // be below everything that merely happens to match. Keeping the answers
    // where the offer was matters just as much: the results replace the row
    // that was pressed, rather than appearing somewhere else on the list.
    var term = filterText.trim()
    if (searchEnabled && term !== "") {
      if (searchedTerm === term) {
        var hits = searchResults
        if (hits.length === 0)
          rows.push({ kind: "note", item: { name: noResultsLabel(), type: "", art_url: "" } })
        else if (root.searchMerged)
          root.appendByService(rows, hits)
        else
          root.appendHits(rows, hits)
      } else {
        rows.push({
          kind: "search",
          item: { name: searchLabel(), type: "", art_url: "" }
        })
      }
    }

    // One door rather than one row per service. A household can reach dozens -
    // 36 here - and a picker that lists a catalogue answers a different
    // question from "what should this room play". Always present and first of
    // the base list: a row whose position never moves is the one thing here
    // that can be learned, and an empty index explains itself. Only
    // `browseServices: []` removes it.
    if (!root.browsingOff)
      rows.push({ kind: "servicesIndex",
                  item: { name: strings.services, type: "", art_url: "" } })
    // A second door, under the first, and only once there is something behind
    // it: an empty history is a household that has played nothing, which is
    // not worth a row that opens onto a note.
    if (root.shownRecent.length > 0 && filterText.trim() === "")
      rows.push({ kind: "recentIndex",
                  item: { name: strings.recentlyPlayed, type: "", art_url: "" } })

    var favs = shownFavorites
    for (var i = 0; i < favs.length; i++) rows.push({ kind: "favorite", item: favs[i] })
    // After the household's own, because favorites are what a household shares
    // and these are what this machine happens to remember.
    var kept = shownBookmarks
    for (var k = 0; k < kept.length; k++) rows.push({ kind: "bookmark", item: kept[k] })

    return rows
  }

  /// A row that is scaffolding rather than a thing: a heading, a way in, a way
  /// back. They carry no art and no second line, whether or not they can be
  /// pressed.
  function structuralRow(kind) {
    return kind === "serviceHeader" || kind === "categoryHeader"
           || kind === "backToResults" || kind === "up" || kind === "search"
           || kind === "servicesIndex" || kind === "recentIndex" || kind === "browseService"
           || kind === "linkService" || kind === "note"
  }

  /// Whether a row can be pressed. Headings and notes are read, not chosen.
  ///
  /// The list holds them inline rather than in a separate section, which is what
  /// lets one keyboard path walk the whole thing - but only if the arrows step
  /// over them, which is what [`stepSelection`](stepSelection) is for.
  function rowActionable(row) {
    if (!row || row.kind === "note") return false
    // A service heading always opens that service. A category heading is only a
    // label once everything it has is on screen - until then it is the way to
    // the rest of it.
    if (row.kind === "categoryHeader") return row.item.more !== ""
    return true
  }

  /// The next row in `delta`'s direction that can actually be pressed.
  ///
  /// Stops at the end rather than wrapping, and stays put when there is nothing
  /// further - the same as walking off either end of a plain list. Falling back
  /// to where it started matters for a list that is *all* headings, which a
  /// service answering nothing would give.
  function stepSelection(delta) {
    var items = root.pickerRows
    for (var i = root.selectedIndex + delta; i >= 0 && i < items.length; i += delta)
      if (root.rowActionable(items[i])) return i
    return root.selectedIndex
  }

  /// Keep the selection on a row that can actually be pressed.
  ///
  /// The rule - "zero, unless this list happens to start with a heading" - is a
  /// fact about `pickerRows`, not about whoever rebuilt it, and it was being
  /// restated at four of the ten sites that reset the selection. Here it is
  /// stated once and every caller goes back to plain `selectedIndex = 0`. No
  /// binding loop: `pickerRows` does not read `selectedIndex`.
  onPickerRowsChanged: {
    var items = root.pickerRows
    if (root.selectedIndex >= items.length || !root.rowActionable(items[root.selectedIndex]))
      root.selectedIndex = root.firstActionable()
  }

  /// The first row worth selecting, for when a list has just been rebuilt.
  function firstActionable() {
    var items = root.pickerRows
    for (var i = 0; i < items.length; i++)
      if (root.rowActionable(items[i])) return i
    return 0
  }

  /// Open one service's whole answer, grouped by category.
  ///
  /// A second search rather than a filter of the rows already held: the merged
  /// list only ever carried the few that survived `--per-service`, so the rest
  /// were never fetched. `--per-service 0` lifts the cap, and naming every
  /// standard category asks for the shelves the top-level sample could not show.
  function openServiceResults(service) {
    root.categoryState = ({})
    root.serviceResults = []
    root.selectedIndex = 0
    // One more than a category will ever show at this tier: the extra row is the
    // only way to know whether "Show all" has anything to offer.
    root.fetchServiceResults(service, root.searchCategoryCount + 1)
  }

  /// Ask one service for everything it has, `depth` rows per category.
  ///
  /// Rows already on screen are left alone while a deeper fetch runs - this is
  /// called again by **Show all**, and blanking the list someone is reading in
  /// order to show them more of it would be a strange way to do it. The status
  /// line says what is happening.
  function fetchServiceResults(service, depth, forCategory) {
    if (!service) return false
    // Cancelled rather than declined. Refusing while one is in flight made
    // pressing a service heading a silent no-op for as long as a deeper fetch
    // took, with nothing on screen to say why.
    serviceResultsProc.running = false
    root.serviceResultsFor = String(service)
    root.pendingDepth = depth
    root.pendingAll = forCategory ? String(forCategory) : ""
    root.serviceResultsStatus = root.strings.searching
    // `--all-categories`, not a list of the six standard names: a service may
    // publish a shelf Sonos never standardised - Hype Machine searches blogs,
    // Sveriges Radio searches radio shows - and those are named by the service,
    // so nothing written here could ask for them. The CLI reads the
    // presentation map; it is the side that knows.
    serviceResultsProc.command = [root.command, "search", "-s", String(service),
                                  "--all-categories",
                                  "--per-service", "0",
                                  "--count", String(depth),
                                  "--json", root.searchedTerm]
    serviceResultsProc.running = true
    return true
  }

  function closeServiceResults() {
    root.selectedIndex = 0
    root.serviceResultsFor = ""
    root.serviceResults = []
    root.serviceResultsStatus = ""
    root.categoryState = ({})
    root.serviceResultsDepth = 0
    // Cancelled, not just ignored: a deeper fetch can be seconds long, and
    // leaving it to run would block the next service heading pressed.
    serviceResultsProc.running = false
    root.pendingAll = ""
  }

  /// One service's rows under a heading per category.
  ///
  /// **Bucketed, not scanned.** The CLI interleaves a service's categories, so
  /// its rows arrive track, artist, album, track, artist, album - consecutive
  /// runs are one row long, and walking them would print a heading above every
  /// single result. Categories keep the order they first appear in, which is the
  /// priority order `pick_categories` applied: tracks, then artists, then albums.
  function appendByCategory(rows, hits) {
    var order = []
    var buckets = ({})
    for (var i = 0; i < hits.length; i++) {
      var category = String(hits[i].category || "")
      if (buckets[category] === undefined) {
        buckets[category] = []
        order.push(category)
      }
      buckets[category].push(hits[i])
    }
    for (var k = 0; k < order.length; k++) {
      var id = order[k]
      var bucket = buckets[id]
      // Three tiers, because six categories at full depth is a list nobody
      // scans: a short list, then `searchCategoryCount` of them, then whatever a
      // deeper fetch brought back. The first step is a local reveal from rows
      // already in hand; only the last one asks the service for more.
      var state = root.categoryState[id]
      var cap = state === "all" ? bucket.length
              : state === "page" ? root.searchCategoryCount
              : root.searchPerCategory
      var shown = bucket.slice(0, cap)
      rows.push({ kind: "categoryHeader",
                  item: { name: root.categoryLabel(id), type: "", art_url: "",
                          category: id,
                          more: root.categoryStep(state, bucket.length) } })
      root.appendHits(rows, shown)
    }
  }

  /// What pressing this category heading would do next, or "" for one with
  /// nothing left to give.
  ///
  /// Decided by which tier it is on rather than by whether rows are hidden,
  /// because on the middle tier both are true at once: a page is showing *and*
  /// there is more behind it, and saying "More" there would promise the small
  /// local reveal that has already happened.
  function categoryStep(state, held) {
    if (state === "all") return ""
    if (state === "page")
      return held > root.searchCategoryCount ? root.strings.showAll : ""
    return held > root.searchPerCategory ? root.strings.more : ""
  }

  /// Open one category by one step: short list to page, page to everything.
  ///
  /// The second step needs rows nobody has fetched, so it asks again and deeper
  /// - once, for every category, because the drill-in asks them all together and
  /// a person who wants all of one usually wants all of the next as well.
  function expandCategory(category) {
    if (!category) return
    var wants = root.categoryState[category] === "page" ? "all" : "page"
    // The last tier needs rows nobody has fetched, so the tier is not entered
    // here - `onStreamFinished` enters it when they arrive. Claiming it now and
    // failing would leave the heading unpressable, presenting the shallow rows
    // as everything there is with no way to ask again.
    if (wants === "all" && root.serviceResultsDepth < root.searchCategoryAll) {
      root.fetchServiceResults(root.serviceResultsFor, root.searchCategoryAll, category)
      return
    }
    root.setCategoryState(category, wants)
  }

  /// Copied rather than mutated: QML only re-evaluates what depends on an object
  /// property when the property itself is set.
  function setCategoryState(category, state) {
    var next = ({})
    for (var k in root.categoryState) next[k] = root.categoryState[k]
    next[category] = state
    root.categoryState = next
  }

  /// A category's heading. Sonos standardised the names, so the common ones get
  /// a word of their own; anything else is shown as the service spelled it,
  /// rather than forced into a bucket it may not belong in.
  function categoryLabel(category) {
    return root.kindLabel(category, category)
  }

  /// A `kind*` string by the name a service used, or `fallback` when nothing has
  /// named it.
  ///
  /// One rule in one place, because there are two vocabularies under the same
  /// `kind*` prefix and they only miss colliding because of a plural: item types
  /// are singular and lower case (`kindTrack` -> "track"), category ids are
  /// plural and Title Case (`kindTracks` -> "Songs"). Three sites built this key
  /// by hand, which is three chances for those to drift into each other.
  function kindLabel(raw, fallback) {
    var word = String(raw)
    var key = "kind" + word.charAt(0).toUpperCase() + word.slice(1).toLowerCase()
    return root.strings[key] || fallback
  }

  /// Hits as plain rows, which is what a single-service search wants.
  ///
  /// A hit is not always a thing to play. Every Mixcloud search result is a
  /// `tag:` collection, so a search can answer entirely in places - and offering
  /// one as a track would hand a container id to `play-item`.
  function appendHits(rows, hits) {
    for (var i = 0; i < hits.length; i++)
      rows.push({ kind: hits[i].container ? "container" : "result", item: hits[i] })
  }

  /// Merged hits under one heading per service, the shape Sonos's mobile app
  /// uses: a service name, the few rows it contributed, then a way to see the
  /// rest of what it found.
  ///
  /// The CLI has already interleaved each service's categories and capped them,
  /// so the order here is only ever preserved - grouping re-reads it rather than
  /// re-deciding it. Services keep the order the CLI sorted them into, linked
  /// first, so the loop walks the hits rather than the service list.
  function appendByService(rows, hits) {
    var at = 0
    while (at < hits.length) {
      var service = String(hits[at].service || "")
      var group = []
      while (at < hits.length && String(hits[at].service || "") === service) {
        group.push(hits[at])
        at++
      }
      // The heading *is* the way in, rather than a row that does nothing above a
      // row that does the going. It is always offered, because the drill-in is
      // not just "the rest of these": it asks every category the service has -
      // playlists, stations, podcasts - where the top level asked three, and it
      // regroups by category. There is always more behind it than is shown.
      rows.push({ kind: "serviceHeader",
                  item: { name: service, type: "", art_url: "", service: service } })
      root.appendHits(rows, group)
    }
  }

  /// Which service a row belongs to, or "" when nothing can say.
  ///
  /// The item's own service first: a browse row, and every hit of a merged
  /// search, comes from a named service that may not be the configured one, and
  /// playing it as though it were would hand one service's id to another.
  /// `searchService` is the fallback only when it names a real service - under
  /// "all" or "linked" it names a *mode*, and `play-item -s all` would be a
  /// confusing way to fail.
  function serviceOf(item) {
    var own = item && item.service ? String(item.service) : ""
    if (own !== "") return own
    return root.searchMerged ? "" : root.searchService
  }

  /// What the search row says, and what a failure says. A merged search names
  /// no single service, so neither sentence can use `%1`.
  function searchLabel() {
    if (!root.searchMerged) return root.strings.searchFor.arg(root.searchService)
    return root.searchOnlyLinked ? root.strings.searchLinked : root.strings.searchEverywhere
  }

  /// Which haystack came up empty. The note is no longer the last row, so it
  /// has to say what it is about rather than leaving the rows beneath it to
  /// imply it.
  function noResultsLabel() {
    // Inside one service's results the haystack is that service, whatever the
    // merged setting says - "Nothing on any service" under a heading naming
    // Deezer would be answering a question nobody asked.
    if (root.serviceResultsFor !== "")
      return root.strings.noResultsOn.arg(root.serviceResultsFor)
    if (!root.searchMerged) return root.strings.noResultsOn.arg(root.searchService)
    return root.strings.noResultsOn.arg(root.searchOnlyLinked
                                        ? root.strings.linkedServices
                                        : root.strings.everywhere)
  }

  function searchFailure() {
    // As above: a merged search can blame nobody, but a drill-in knows exactly
    // which service did not answer.
    if (root.serviceResultsFor !== "")
      return root.strings.searchError.arg(root.serviceResultsFor)
    return root.searchMerged
      ? root.strings.searchFailed
      : root.strings.searchError.arg(root.searchService)
  }

  /// A frame's identity, for telling "the reply I am waiting for" from "a reply
  /// to somewhere I have already left".
  function browseKey(frame) {
    return frame ? frame.service + "\u0000" + frame.id : ""
  }

  function activateRow(row) {
    if (!row) return
    if (row.kind === "favorite") root.playFavorite(root.pickingFor, row.item)
    else if (row.kind === "bookmark") root.playBookmark(root.pickingFor, row.item)
    else if (row.kind === "result") root.playSearchResult(root.pickingFor, row.item)
    else if (row.kind === "search") root.runSearch()
    else if (row.kind === "servicesIndex") root.openServicesIndex()
    else if (row.kind === "recentIndex") root.openRecent()
    else if (row.kind === "recent") root.playRecent(root.pickingFor, row.item)
    else if (row.kind === "serviceHeader") root.openServiceResults(row.item.service)
    else if (row.kind === "categoryHeader") root.expandCategory(row.item.category)
    else if (row.kind === "backToResults") root.closeServiceResults()
    else if (row.kind === "browseService") root.browseInto(row.item.service, "root", row.item.service)
    else if (row.kind === "linkService") root.linkService(row.item.service)
    else if (row.kind === "container") {
      // An album or a playlist plays, whole; its chevron, or Right, opens it.
      // Every other container is only a place to go.
      if (root.playsWhole(row.item)) root.playSearchResult(root.pickingFor, row.item)
      else root.openRow(row)
    }
    else if (row.kind === "browseItem") root.playBrowseItem(root.pickingFor, row.item)
    else if (row.kind === "up") root.browseUp()
    // "note" is not actionable; selecting it and pressing Enter does nothing,
    // which is better than closing the picker on a row that said "Nothing
    // found".
  }

  /// Go into a row rather than play it: what its chevron does, and Right. False
  /// for a row with nothing behind it.
  function openRow(row) {
    if (!row) return false
    if (row.kind === "container") {
      // The row's own service when it has one - a container can arrive as a
      // *search* hit, with no browse frame open to inherit a service from.
      root.browseInto(row.item.service || (root.browseFrame ? root.browseFrame.service : ""),
                      row.item.id, row.item.name,
                      root.playsWhole(row.item) ? String(row.item.type) : "")
      return true
    }
    if (row.kind === "browseService" || row.kind === "servicesIndex"
        || row.kind === "recentIndex" || row.kind === "serviceHeader") {
      root.activateRow(row)
      return true
    }
    return false
  }

  readonly property var shownBookmarks: {
    var needle = filterText.toLowerCase().trim()
    if (needle === "") return bookmarks
    var found = []
    for (var i = 0; i < bookmarks.length; i++) {
      var b = bookmarks[i]
      var name = String(b.name || "").toLowerCase()
      var service = String(b.service || "").toLowerCase()
      var by = String(b.description || "").toLowerCase()
      if (name.indexOf(needle) !== -1 || service.indexOf(needle) !== -1
          || by.indexOf(needle) !== -1)
        found.push(b)
    }
    return found
  }

  // The picker dismisses itself, rather than the widget: see close() above.
  QtObject {
    id: pickerOwner
    function close() { root.closePicker() }
  }

  QtObject {
    id: queueOwner
    function close() { root.closeQueue() }
  }

  function openPicker(room) {
    root.focusedName = room
    root.clearSearch()
    root.pickingFor = room
    // One surface at a time; the rooms popup is where this was chosen from.
    root.popupOpen = false
    // Also the cursor and the filter, through resetBrowseView.
    root.clearBrowse()
    root.loadFavorites()
    root.loadBookmarks()
    root.loadRecent()
    if (!(root.canStartAtTrack && root.canSkipWait) && !trackFlagProc.running) trackFlagProc.running = true
    // Re-read on every open, like favorites: an account linked in a terminal
    // minutes ago should not need a shell restart to reach the picker.
    root.loadLinkedServices()
    // The household's own list and what can be linked, likewise once per open
    // and in every mode - not only under `browseServices: "all"`. The Services
    // index is the one surface where a service with no token is visible, so
    // without this "link what it cannot reach" is silently unavailable in the
    // default and "linked" modes. These two do reach the LAN (a player and its
    // service list), which is why they load here, once, and not each time the
    // door is opened.
    root.loadHouseholdServices()
  }

  function closePicker() {
    root.pickingFor = ""
    root.filterText = ""
    root.clearSearch()
    root.clearBrowse()
  }

  function clearSearch() {
    root.searchResults = []
    root.searchStatus = ""
    root.searchedTerm = ""
    root.pendingTerm = ""
    // The drill-in belongs to a search; without this, closing the picker and
    // reopening it would land inside one service's results for a term that is
    // no longer typed anywhere.
    root.closeServiceResults()
  }

  /// This session's own night/speech toggles, keyed `<room>:<metadata key>`.
  /// Never cleared: nothing arrives to clear them against - see
  /// [`soundbarState`] - so the last thing this widget did is the best answer
  /// it has until the daemon is restarted and re-reads the room.
  property var pendingSoundbar: ({})

  /// Rooms still to re-read, oldest first. One at a time: a household has one
  /// or two soundbars and the popup is rarely open, so a queue costs nothing
  /// and spares the shell three subprocesses at once.
  property var soundbarQueue: []

  /// Re-read night sound and speech enhancement for every room now on its TV
  /// input, because nothing pushes them.
  ///
  /// `RenderingControl` carries these as GENA `LastChange` events, which need
  /// the player to connect back to us - the one transport x2rock rules out, so
  /// the daemon's values are right when it read them and never again. The popup
  /// opening is the moment freshness matters and the only moment it is worth
  /// spending a subprocess on; closed, this costs nothing at all.
  function refreshSoundbar() {
    var due = []
    for (var i = 0; i < root.rooms.length; i++) {
      var p = root.rooms[i]
      // `eq` reads over UPnP, so with it off the read can only fail.
      if (p && root.onTvInput(p) && !root.upnpOff(p)) due.push(p.identity)
    }
    root.soundbarQueue = due
    root.nextSoundbarRead()
  }

  function nextSoundbarRead() {
    if (soundbarReadProc.running || root.soundbarQueue.length === 0) return
    var rest = root.soundbarQueue.slice()
    var room = rest.shift()
    root.soundbarQueue = rest
    soundbarReadProc.room = room
    soundbarReadProc.command = [root.command, "-r", room, "eq", "--json"]
    soundbarReadProc.running = true
  }

  Process {
    id: soundbarReadProc
    property string room: ""
    onExited: function(code) { root.nextSoundbarRead() }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (!text || text.trim() === "") return
        var eq
        try {
          eq = JSON.parse(text)
        } catch (e) {
          return
        }
        // Straight into the overlay the buttons already read: a value read a
        // moment ago outranks one the daemon read at startup, and this is the
        // same slot a press writes, so the two cannot disagree about which
        // wins.
        var overlay = {}
        for (var k in root.pendingSoundbar) overlay[k] = root.pendingSoundbar[k]
        if (typeof eq.night_mode === "boolean")
          overlay[soundbarReadProc.room + ":nightMode"] = eq.night_mode
        if (typeof eq.dialog_enhancement === "boolean")
          overlay[soundbarReadProc.room + ":enhanceDialog"] = eq.dialog_enhancement
        root.pendingSoundbar = overlay
      }
    }
  }

  Process {
    id: soundbarProc
    onExited: function(code) {
      // The overlay stands either way. A failed write leaves the button
      // showing something the room is not, which is wrong - but so is
      // snapping back to a daemon value that is equally stale, and the
      // journal is where a refused `eq` is worth reading.
      if (code !== 0) console.warn("x2rock: eq write failed, code " + code)
    }
  }

  Process {
    id: favoritesProc
    command: [root.command, "favorites", "--json"]
    onExited: function(code) {
      if (code !== 0 && !root.favoritesLoaded)
        root.favoritesStatus = root.strings.favoritesError
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        // The CLI prints `[]` for none; nothing at all is a failure, and the
        // exit code says so. Reading it as an empty list would mark the load
        // done and leave the error branch above with nothing left to do.
        if (!text || text.trim() === "") return
        var parsed
        try {
          parsed = JSON.parse(text)
        } catch (e) {
          root.favoritesStatus = root.strings.favoritesError
          return
        }
        if (!Array.isArray(parsed)) {
          root.favoritesStatus = root.strings.favoritesError
          return
        }
        root.favorites = parsed
        root.favoritesLoaded = true
        root.favoritesStatus = parsed.length > 0 ? "" : root.strings.noFavorites
      }
    }
  }

  // Its own Process, deliberately. A hung or failed search is confined to this
  // object: rooms, transport and volume all come from MPRIS and never wait on
  // it. The failure handling copies favoritesProc's, and for the same reasons.
  Process {
    id: searchProc
    onExited: function(code) {
      if (code !== 0) {
        // Blunt from the CLI, gentle here: the results already on screen stay,
        // and the failure is one line rather than an empty list.
        root.searchStatus = root.searchFailure()
        root.pendingTerm = ""
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var items = root.itemsFrom(text)
        if (items === null) {
          root.searchStatus = root.searchFailure()
          return
        }
        // Before the rows change, not after: `onPickerRowsChanged` settles the
        // selection onto something pressable, and a reset that lands after it
        // simply undoes that - which put the cursor back on a service heading.
        root.selectedIndex = 0
        root.searchResults = items
        // The reply answers what was asked, which may no longer be what is
        // typed. Binding to pendingTerm rather than to the field is what keeps
        // a slow answer from appearing under a query nobody made.
        root.searchedTerm = root.pendingTerm
        root.searchStatus = ""
      }
    }
  }

  // Restarted on every keystroke, so it only fires once typing stops. Its own
  // object rather than a flag on the field: the field should not have to know
  // what a search costs.
  Timer {
    id: searchAfterTyping
    interval: root.searchDelay
    repeat: false
    onTriggered: {
      // A search already in flight is not a reason to drop this one - the term
      // has moved on since it started - so wait for it rather than give up.
      if (searchProc.running) return searchAfterTyping.restart()
      root.runSearch()
    }
  }

  /// Arm the delay, or stand down, for whatever is now in the filter box.
  ///
  /// Nothing to search, already searched, or sitting inside one service's
  /// results - where the box holds the term and nothing reads it - all mean the
  /// timer should not be running at all.
  function armSearch() {
    var term = root.filterText.trim()
    if (root.searchDelay === 0 || !root.searchEnabled || term === ""
        || root.searchedTerm === term || root.serviceResultsFor !== "") {
      searchAfterTyping.stop()
      return
    }
    searchAfterTyping.restart()
  }

  function runSearch() {
    searchAfterTyping.stop()
    var term = root.filterText.trim()
    if (term === "" || !root.searchEnabled || searchProc.running) return
    root.pendingTerm = term
    root.searchStatus = root.strings.searching
    // No `-s` at all is what makes the CLI fan out; naming a service is what
    // makes it ask one. The two are the same command either way.
    var command = [root.command, "search", "--json",
                   "--count", String(root.searchCount)]
    if (!root.searchMerged) command.push("-s", root.searchService)
    else if (root.searchOnlyLinked) command.push("--only-linked")
    // A list in priority order, passed through as the CLI takes it. Left empty
    // the CLI picks for itself: the service's `all` where it declares one, else
    // tracks, artists and albums, else whatever it lists first. Setting it is
    // worth doing for a library-shaped service - Plex has no `all` and leads
    // with artists, so a song title typed at it finds nothing.
    if (root.searchCategory !== "") command.push("-c", root.searchCategory)
    // How many rows one service contributes once its categories are
    // interleaved. Only meaningful merged, where a heading is drawn per service
    // and this is what sits under it.
    if (root.searchMerged) command.push("--per-service", String(root.searchPerService))
    command.push(term)
    searchProc.command = command
    searchProc.running = true
  }

  // Its own Process, for the reason searchProc has one: this leaves the LAN, and
  // a service that hangs must not reach anything the daemon does.
  //
  // It is also the one process this file cancels (`fetchServiceResults`,
  // `closeServiceResults`), and a cancelled run's exit and its stream both land
  // *after* the replacement is armed or the surface is gone. So both handlers
  // begin by asking whether the reply is still theirs: `running` is true only
  // for a stale exit - a process reports its own with it false - and
  // `serviceResultsFor` is empty once the drill-in has been left. Acting on a
  // stale reply would clear the `pendingAll` the new fetch just set, so its
  // category would never expand, or write a failure onto a closed surface.
  Process {
    id: serviceResultsProc
    onExited: function(code) {
      if (serviceResultsProc.running || root.serviceResultsFor === "") return
      // The tier goes with it: a heading that could not be filled must still
      // offer to try, rather than sit there claiming to show everything.
      if (code !== 0) {
        root.serviceResultsStatus = root.searchFailure()
        root.pendingAll = ""
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (serviceResultsProc.running || root.serviceResultsFor === "") return
        var items = root.itemsFrom(text)
        if (items === null) {
          root.serviceResultsStatus = root.searchFailure()
          root.pendingAll = ""
          return
        }
        // Only now is the depth true of what is on screen, and only now has the
        // category that asked for everything actually got it.
        root.serviceResultsDepth = root.pendingDepth
        root.serviceResults = items
        root.serviceResultsStatus = ""
        if (root.pendingAll !== "") {
          root.setCategoryState(root.pendingAll, "all")
          root.pendingAll = ""
        }
        // No selection reset: this also runs for a deeper fetch under someone
        // reading the list, and throwing them back to the top of it in order to
        // show them more of it would be a strange way to go about it. A fresh
        // drill-in already set the index, and `onPickerRowsChanged` settles it.
      }
    }
  }

  // Its own Process again, for the reasons searchProc has one: browsing leaves
  // the LAN, and a service that hangs must not reach anything the daemon does.
  Process {
    id: browseProc
    onExited: function(code) {
      // Deferred for the reason `queueProc` defers its own: this and
      // `onStreamFinished` can land in either order.
      Qt.callLater(root.resyncBrowse)
      if (code !== 0 && root.browseAskedHere()) {
        // Gentle here, blunt in the CLI. A container that will not open leaves
        // the path where it is, so "back" still works: the alternative is
        // dropping someone out of a tree they were halfway down.
        root.browseStatus = root.strings.browseError
      }
      // A service's root is where the CLI learns whether it can be walked at
      // all, and it records the answer; re-reading the lists (two local files)
      // is what takes a service that just refused, or answered with nothing,
      // out of Services before the index is shown again.
      if (root.browseStack.length === 1) {
        root.loadLinkedServices()
        if (root.browseAllServices) root.loadHouseholdServices()
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        // A reply for a frame since left. Shown under the one now open, its
        // rows would carry their places into the wrong album.
        if (!root.browseAskedHere()) return
        // `[]` is an empty container, which is an answer.
        var items = root.itemsFrom(text)
        if (items === null) {
          root.browseStatus = root.strings.browseError
          return
        }
        // Each song's place in the whole list, taken here so that filtering
        // the list cannot renumber it.
        var place = 0
        for (var i = 0; i < items.length; i++)
          if (!items[i].container) items[i].place = ++place
        root.browseItems = items
        root.browseAnsweredFor = root.browseKey(root.browseFrame)
        root.browseStatus = ""
        root.selectedIndex = 0
      }
    }
  }

  /// Descend. The frame is pushed before the reply arrives so the path and the
  /// back row are correct while it is still in flight. `kind` is the container's
  /// own when the queue takes it whole, and empty otherwise.
  function browseInto(service, id, title, kind) {
    // A browse frame and the drill-in are both full-surface, and `pickerRows`
    // answers the drill-in first - so opening a container from inside one would
    // fetch the frame, grow the stack and show none of it. The drill-in is
    // exactly where containers are common: its artists, albums and playlists
    // buckets are nothing else.
    root.closeServiceResults()
    if (!service || !id) return
    var stack = root.browseStack.slice()
    stack.push({ service: service, id: id, title: String(title || id),
                 kind: String(kind || "") })
    root.browseStack = stack
    root.resetBrowseView()
    root.fetchBrowse()
  }

  /// Everything a frame change leaves behind: the rows and the reply they came
  /// from, any status, the cursor, and the filter. The filter belonged to the
  /// list being left, and carrying it into a new container would hide most of
  /// it for a reason nobody could see. Every push, pop and open of the picker
  /// did this by hand; the stack itself is the one thing they each do
  /// differently, so it stays with the caller.
  function resetBrowseView() {
    root.browseItems = []
    root.browseAnsweredFor = ""
    root.browseStatus = ""
    root.selectedIndex = 0
    root.filterText = ""
    filterField.text = ""
  }

  /// Open the services index. A push like `browseInto`, minus the fetch: the
  /// list is `browseServices`, which is already known.
  function openRecent() {
    var stack = root.browseStack.slice()
    stack.push({ service: "", id: root.recentFrameId, title: root.strings.recentlyPlayed })
    root.browseStack = stack
    root.resetBrowseView()
  }

  function openServicesIndex() {
    var stack = root.browseStack.slice()
    stack.push({ service: "", id: root.servicesFrameId, title: root.strings.services })
    root.browseStack = stack
    root.resetBrowseView()
  }

  /// Back one level, and out to favorites from the top.
  function browseUp() {
    var stack = root.browseStack.slice()
    stack.pop()
    root.browseStack = stack
    root.resetBrowseView()
    if (stack.length > 0) root.fetchBrowse()
  }

  function fetchBrowse() {
    var frame = root.browseFrame
    // A frame naming no service is the index, which answers itself.
    if (!frame || !frame.service) return
    root.browseStatus = root.strings.browseLoading
    // `resyncBrowse` comes back for this frame when that run ends.
    if (browseProc.running) return
    root.browseAskedFor = root.browseKey(frame)
    browseProc.command = [root.command, "browse", "-s", frame.service,
                          "--json", "--count", String(root.browseCount), frame.id]
    browseProc.running = true
  }

  /// Fetch the frame on screen if the run that just ended was for another one.
  function resyncBrowse() {
    if (!root.browseAskedHere()) root.fetchBrowse()
  }

  function browseAskedHere() {
    return root.browseAskedFor === root.browseKey(root.browseFrame)
  }

  function clearBrowse() {
    root.browseStack = []
    root.resetBrowseView()
  }

  /// Whether a row can be added to a queue, which the CLI decides rather than
  /// this file. `search`/`browse --json` carry `queueable` for exactly this:
  /// a live stream has no queue form, a container may be refused even when a
  /// service marks it playable, and a service missing from the player's type
  /// list has no cdudn to name the account with. Only the CLI knows the third.
  ///
  /// Strictly `=== true`, like every other flag read here: an older CLI sends
  /// no such field, and undefined must hide the button rather than offer one
  /// that cannot work.
  function canQueue(item) {
    return !!(item && item.queueable === true) && !root.householdUpnpOff
  }

  /// Whether pressing a container plays it: an album or a playlist, which the
  /// player expands into the queue itself. `canQueue` is asked as well because a
  /// household with UPnP off has no queue to put it in, and then opening it is
  /// all that works. An audiobook is queueable too but is left to its chapters.
  function playsWhole(item) {
    return !!(item && item.container) && root.canQueue(item)
           && String(item.type || "").toLowerCase() !== "audiobook"
  }

  Process {
    id: queueItemProc
    // Adding is an edit like any other, so the open panel has to hear about it.
    onExited: root.loadQueue()
  }

  /// Add without playing, and without closing the picker - the point of a
  /// separate button is queueing several things in a row, which a picker that
  /// dismissed itself would make worse than pressing play once.
  function queueSearchResult(room, item) {
    if (!item || queueItemProc.running || !root.canQueue(item)) return
    var service = root.serviceOf(item)
    if (service === "") return
    var command = [root.command, "queue-item", "-s", service,
                   String(item.id), "--title", String(item.name || ""),
                   "-r", room]
    if (item.type) command.push("--kind", String(item.type))
    queueItemProc.command = command
    queueItemProc.running = true
  }

  // `play-item`, not `search --play N`: the widget already holds the id, and
  // re-running the search to find it again would cost a second round trip and
  // could land on a different hit if the service reordered.
  // `song` is a row of the album or playlist `item`, to start it at.
  function playSearchResult(room, item, song) {
    if (!item || playProc.running) return
    var service = root.serviceOf(item)
    if (service === "") return
    root.startPlay(room, root.playItemArgs(service, item, song), item.name)
  }

  function playItemArgs(service, item, song) {
    // The row's kind decides how it plays: a live stream is streamed, and
    // anything on-demand has to go in the queue, because the player is the only
    // thing that can resolve a service's protected media. Passing it saves the
    // CLI a guess it would otherwise have to make by trying and falling back.
    var args = ["play-item", "-s", service, String(item.id),
                "--title", String(item.name || "")]
    if (item.type) args.push("--kind", String(item.type))
    // The first song needs only its name: should the album or playlist not go in
    // the queue, the CLI plays the song by itself.
    if (song && root.canSkipWait)
      args.push("--track", String(song.place), "--song", String(song.id),
                "--song-title", String(song.name || ""))
    else if (song && song.place > 1)
      args.push("--track", String(song.place))
    return args
  }

  /// Run one play and give way to the rooms. Not waited for past the player
  /// accepting it: the next pick needs the process, and why a room went silent
  /// comes from the daemon.
  function startPlay(room, args, name) {
    root.focusedName = room
    root.playFailedIn = ""
    playProc.room = room
    playProc.name = String(name || "")
    // `favorite` never waits, and has no such flag.
    var skipWait = root.canSkipWait && args[0] !== "favorite"
    playProc.command = [root.command].concat(args, skipWait ? ["--no-wait"] : [], ["-r", room])
    playProc.running = true
    root.closePicker()
    root.backToRooms()
  }

  /// A row inside an open container. A song in an album or a playlist plays the
  /// container from that song, so the rest follows it; anything else plays alone.
  function playBrowseItem(room, item) {
    var frame = root.browseFrame
    var place = item ? Number(item.place) || 0 : 0
    if (!frame || !frame.kind || place < 1 || !root.canQueue(item)
        || (place > 1 && !root.canStartAtTrack)) {
      root.playSearchResult(room, item)
      return
    }
    root.playSearchResult(room, { id: frame.id, name: frame.title, type: frame.kind,
                                  service: frame.service }, item)
  }

  // Asked of the help text rather than the version: a build from source between
  // releases has the flag and still calls itself 0.2.0.
  Process {
    id: trackFlagProc
    command: [root.command, "play-item", "--help"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        root.canStartAtTrack = /--track\b/.test(text || "")
        root.canSkipWait = /--song-title\b/.test(text || "")
      }
    }
  }

  Process {
    id: bookmarksProc
    command: [root.command, "bookmarks", "--json"]
    onExited: function(code) {
      // Quieter than favorites on purpose: an empty bookmark list is the normal
      // state until someone keeps something, so a failure here says nothing and
      // simply leaves the section absent rather than claiming an error.
      if (code === 0) root.bookmarksLoaded = true
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (!text || text.trim() === "") return
        try {
          var parsed = JSON.parse(text)
          if (Array.isArray(parsed)) root.bookmarks = parsed
        } catch (e) {
          // Leave whatever was already listed; see the favorites picker.
        }
      }
    }
  }

  function loadBookmarks() {
    if (bookmarksProc.running) return
    bookmarksProc.running = true
  }

  /// Service names out of one `--json` array, deduplicated and sorted by name,
  /// or `null` for a reply that is not one - empty, unreadable, or not an array.
  ///
  /// `pick` turns one entry into its name, or `""` to leave it out. Three
  /// `Process` handlers - accounts, linkable, household - each carried this
  /// body, and each caller's `null` branch is the same: keep what was already
  /// known. By name because the CLI's order is by service id, and "181 before
  /// 254" means nothing to someone reading a list of rows.
  function sortedNames(text, pick) {
    if (!text || text.trim() === "") return null
    var parsed
    try {
      parsed = JSON.parse(text)
    } catch (e) {
      return null
    }
    if (!Array.isArray(parsed)) return null
    var names = []
    for (var i = 0; i < parsed.length; i++) {
      var name = pick(parsed[i])
      if (name !== "" && names.indexOf(name) === -1) names.push(name)
    }
    names.sort(function(a, b) { return a.localeCompare(b) })
    return names
  }

  // `x2rock link` is already the act of configuration - a deliberate statement
  // that this household uses that service from this machine - so the picker
  // reads what it left behind rather than asking for the same names to be
  // typed a second time into `shell.json`. Failure is silent because the
  // fallback is exactly the un-discovered default: a row for `searchService`.
  Process {
    id: accountsProc
    command: [root.command, "accounts", "--here", "--json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        // A service the CLI has found nothing to walk in - refused, like Apple
        // Music and YouTube Music, or empty, like Sonos Radio - is left out.
        // Strictly `=== false`: `null` is "not browsed yet", and an older CLI
        // sends no such field, and both keep the row.
        var names = root.sortedNames(text, function(entry) {
          if (!entry || entry.browsable === false) return ""
          return String(entry.service || "")
        })
        // Leave whatever was already known; see the favorites picker.
        if (names !== null) root.linkedServices = names
      }
    }
  }

  function loadLinkedServices() {
    if (accountsProc.running) return
    accountsProc.running = true
  }

  // The link itself. Long-running by nature - it waits for someone to finish in
  // a browser - so nothing here waits on it; the lists are re-read when it ends.
  Process {
    id: linkProc
    onExited: function(code) {
      root.loadHouseholdServices()
      root.loadLinkedServices()
    }
  }

  // What could be linked and is not, for the one list that shows such a thing.
  // Silent on failure like its neighbour: the fallback is an index with no link
  // rows in it, which is exactly what this widget did before.
  Process {
    id: linkableProc
    command: [root.command, "link", "--json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var names = root.sortedNames(text, function(entry) {
          return (entry && !entry.linked && entry.name) ? String(entry.name) : ""
        })
        // Leave whatever was already known.
        if (names !== null) root.linkableServices = names
      }
    }
  }

  // The household's own catalogue, for `"browseServices": "all"`. Reads the
  // cached list the CLI keeps, so it costs no round trip until something is
  // actually chosen - the same rule the rest of this picker follows. Failure is
  // silent, like the accounts read: the fallback is the list already in hand.
  Process {
    id: servicesProc
    command: [root.command, "browse", "--json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        var names = root.sortedNames(text, function(entry) { return String(entry || "") })
        // Leave whatever was already known; see the favorites picker.
        if (names !== null) root.householdServices = names
      }
    }
  }

  /// Start linking one service, which opens its login page in a browser.
  ///
  /// **This buys search and browse, not playback.** The token it stores is this
  /// machine's; what makes a service's tracks *queue* is the household holding
  /// its own account, which is added in the Sonos app and which nothing here can
  /// do - `musicServiceAccounts:1 match` refuses every way it has been asked.
  /// So the row says "link", and a linked service that still will not queue is
  /// not a failure of this button.
  ///
  /// The picker closes: the next thing is a browser window, and a popup waiting
  /// behind it for up to seven minutes helps nobody.
  function linkService(service) {
    if (!service || linkProc.running) return
    linkProc.command = [root.command, "link", String(service)]
    linkProc.running = true
    root.closePicker()
  }

  function loadHouseholdServices() {
    if (!servicesProc.running) servicesProc.running = true
    // Alongside it, because the index shows both and one without the other is
    // half a list.
    if (!linkableProc.running) linkableProc.running = true
  }

  // By name, which is what `bookmark` matches on, and which is unique enough:
  // keeping the same object twice replaces rather than duplicates.
  function playBookmark(room, item) {
    if (!item || playProc.running) return
    root.startPlay(room, ["bookmark", String(item.name || "")], item.name)
  }

  Process {
    id: playProc
    property string room: ""
    property string name: ""
    onExited: function(code) {
      if (code === 0) return
      root.playFailedText = root.strings.playError.arg(playProc.name)
      root.playFailedIn = playProc.room
      playFailedTimer.restart()
    }
  }

  Timer {
    id: playFailedTimer
    interval: 8000
    onTriggered: root.playFailedIn = ""
  }

  // Cover art goes through `x2rock art`, never straight to an `Image`: that
  // command fetches only https or a speaker's own :1400, caps each image in
  // bytes and time, checks it is an image, and keeps it in a bounded cache.
  // What comes back is a local file, and `CoverArt` loads nothing else.
  //
  // `artFiles` maps an art URL to its file URL - or to "" once a fetch has
  // failed, so the placeholder shows and the URL is not asked for again
  // until the popup next opens. A URL not in it yet is queued, and sent in
  // batches to up to four processes at once, each printing a row the moment
  // its image lands (`--each`): one slow CDN holds up its own cover, not the
  // list, and a list opened meanwhile does not wait behind it.
  property var artFiles: ({})
  // Plain JS state, not read by any binding, so changing it notifies nothing:
  // what is waiting, what a process has been given, what has landed but not
  // yet been folded into `artFiles`, and how many processes are out.
  property var artWanted: []
  property var artInFlight: ({})
  property var artLanded: ({})
  property int artRunning: 0

  function artFor(url) {
    if (!url) return ""
    var file = root.artFiles[url]
    if (file !== undefined) return file
    // Runs inside the bindings that ask, and runs again for every URL still
    // loading each time `artFiles` moves - so anything already asked for is
    // left alone rather than queued twice.
    if (root.artInFlight[url] !== true && root.artWanted.indexOf(url) < 0) {
      root.artWanted.push(url)
      Qt.callLater(root.fetchArt)
    }
    return ""
  }

  function fetchArt() {
    while (root.artRunning < 4 && root.artWanted.length > 0) {
      var batch = root.artWanted.slice(0, 40)
      root.artWanted = root.artWanted.slice(40)
      for (var i = 0; i < batch.length; i++) root.artInFlight[batch[i]] = true
      var proc = artProcComponent.createObject(root, {
        asked: batch,
        command: [root.command, "art", "--each"].concat(batch)
      })
      if (!proc) {
        root.artFinished(batch)
        continue
      }
      root.artRunning++
      proc.running = true
    }
  }

  // One `--each` row: noted now, folded in with whatever else lands this turn.
  function artRow(line) {
    var row
    try {
      row = JSON.parse(line)
    } catch (e) {
      return
    }
    if (!row || !row.url) return
    root.artLanded[row.url] = row.path ? "file://" + encodeURI(row.path) : ""
    delete root.artInFlight[row.url]
    Qt.callLater(root.foldArt)
  }

  function foldArt() {
    var landed = root.artLanded
    root.artLanded = ({})
    if (Object.keys(landed).length === 0) return
    var next = ({})
    // A long session sees a great many covers; start over rather than grow.
    if (Object.keys(root.artFiles).length < 1000)
      for (var k in root.artFiles) next[k] = root.artFiles[k]
    for (var u in landed) next[u] = landed[u]
    root.artFiles = next
  }

  // A process is done: anything it was given and never answered for - an
  // x2rock too old to have `art` answers for none of it - is a failure.
  function artFinished(asked) {
    for (var i = 0; i < asked.length; i++) {
      if (root.artInFlight[asked[i]] === true) {
        delete root.artInFlight[asked[i]]
        root.artLanded[asked[i]] = ""
      }
    }
    Qt.callLater(root.foldArt)
    Qt.callLater(root.fetchArt)
  }

  function retryFailedArt() {
    var next = ({})
    var dropped = false
    for (var k in root.artFiles) {
      if (root.artFiles[k] === "") dropped = true
      else next[k] = root.artFiles[k]
    }
    if (dropped) root.artFiles = next
  }

  Component {
    id: artProcComponent
    Process {
      id: artProc
      property var asked: []
      stdout: SplitParser {
        onRead: function(line) { root.artRow(line) }
      }
      onExited: function(code) {
        root.artRunning--
        root.artFinished(artProc.asked)
        artProc.destroy()
      }
    }
  }

  // Re-read on every open. Favorites change rarely, but they do change - and
  // whoever added one in the Sonos app should not have to restart the shell to
  // see it. The list already on screen stays up while this runs, so a refresh
  // costs nothing visible; only a first load has anything to say.
  function loadFavorites() {
    if (favoritesProc.running) return
    if (!root.favoritesLoaded) root.favoritesStatus = root.strings.loading
    favoritesProc.running = true
  }

  // By id, not name: ids are unambiguous, and these names run to emoji and
  // full-width brackets. Passed as arguments rather than a command line, so
  // nothing needs quoting.
  // Recently played, re-read on every open like favorites: what played a
  // minute ago in the Sonos app belongs at the top now. Silent on failure -
  // the door simply does not appear, which is what a household with no
  // history shows anyway.
  Process {
    id: recentProc
    command: [root.command, "recent", "--json"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (!text || text.trim() === "") return
        try {
          var parsed = JSON.parse(text)
          if (Array.isArray(parsed)) root.recent = parsed
        } catch (e) {}
      }
    }
  }

  function loadRecent() {
    if (recentProc.running) return
    recentProc.running = true
  }

  /// `replay` rather than `play-item`: the history names its item by the triple
  /// the player loads directly, and the CLI swaps a dead account for the live
  /// one on the way.
  function playRecent(room, item) {
    if (!item || playProc.running) return
    root.startPlay(room, ["replay", String(item.id)], item.name)
  }

  function playFavorite(room, favorite) {
    if (!favorite || playProc.running) return
    root.startPlay(room, ["favorite", String(favorite.id)], favorite.name)
  }

  /// Choosing something to play is the end of that errand, so the panel that
  /// chose it gives way to the list it was opened from, where the room is
  /// right there to pause or turn up. Escape still means gone, not back - and
  /// editing a queue or building a group is not an errand that ends with one
  /// row, so those panels stay where they are.
  function backToRooms() {
    root.popupOpen = true
  }

  /// What a soundbar is receiving, empty unless it is on its TV input.
  function inputFormatOf(player) {
    var md = player && player.metadata ? player.metadata["x2rock:inputFormat"] : null
    return md ? String(md) : ""
  }

  // `browse --json` and `search --json` answer `{total, index, items}`. They
  // answered a bare array before paging existed, and the binary on PATH is not
  // always the one this widget shipped with - a half-finished upgrade, or a
  // build in ~/.local/bin older than the plugin - so both shapes are accepted
  // rather than letting an ordering accident empty the picker. Returns null
  // for anything that is neither, which every caller treats as an error.
  function itemsIn(parsed) {
    if (Array.isArray(parsed)) return parsed
    if (parsed && Array.isArray(parsed.items)) return parsed.items
    return null
  }

  /// Rows out of one `--json` reply, or `null` for a reply that is not one.
  ///
  /// Three `Process` handlers - search, browse, and one service's results - each
  /// carried this line for line, differing only in which status property they
  /// wrote. `null` covers an empty body as well as an unreadable one: a command
  /// that said nothing cannot be left to the exit code, since a search can exit
  /// 0 with nothing on stdout, and every caller's `null` branch already writes
  /// the failure and drops what was pending - so "Searching…" never outlives
  /// the process. `[]` is a real answer meaning the service has nothing, and
  /// reading a non-answer as that would replace an error with a wrong result.
  function itemsFrom(text) {
    if (!text || text.trim() === "") return null
    // A reply this large did not come from a healthy run - x2rock bounds what it
    // prints - so it is treated as unreadable rather than parsed and held.
    if (text.length > root.maxReplyBytes) return null
    var parsed
    try {
      parsed = JSON.parse(text)
    } catch (e) {
      return null
    }
    return root.itemsIn(parsed)
  }

  /// One of the daemon's namespaced boolean keys. `=== true` rather than a
  /// truthy test on purpose: an absent key is "nothing to say about this
  /// room", not "false", and the two differ for the soundbar settings.
  function metaFlag(player, key) {
    return !!(player && player.metadata && player.metadata[key] === true)
  }

  /// Whether the room is on its TV input; the format can be empty there too.
  function onTvInput(player) {
    return root.metaFlag(player, "x2rock:onTvInput")
  }

  /// Whether this room is muted. Its MPRIS volume reads zero while it is - that
  /// is what is heard - so the flag is the only way to tell muted from turned
  /// down, and [`volumeLevelOf`] is the only way to see where it will come back.
  function isMuted(player) {
    return root.metaFlag(player, "x2rock:muted")
  }

  /// Whether this room's volume is set somewhere this cannot reach: line-level
  /// output into an amplifier. The CLI refuses a change on one and says to use
  /// the amplifier, so the slider comes off rather than sitting there inert.
  function fixedVolume(player) {
    return root.metaFlag(player, "x2rock:fixedVolume")
  }

  /// Where the slider sits.
  ///
  /// The heard volume, which is the canonical MPRIS property and is announced
  /// on every change - except under mute, where it reads zero by design and the
  /// published level is the only thing that says where the room will come back.
  /// Reading the published level always would work only as long as the daemon
  /// announces it on every change, and a slider that trusts a metadata key to
  /// track a property is one release away from sitting still.
  function volumeLevelOf(player) {
    if (!player) return 0
    if (!root.isMuted(player)) return player.volumeSupported ? player.volume : 0
    var published = player.metadata ? player.metadata["x2rock:volumeLevel"] : undefined
    if (published !== undefined && published !== null && String(published) !== "") {
      var level = Number(published)
      if (!isNaN(level)) return Math.max(0, Math.min(1, level / 100))
    }
    return player.volumeSupported ? player.volume : 0
  }

  /// Whether the room has nothing loaded at all - the Sonos app's "No Content":
  /// no current item, no container, a queue that was cleared. The daemon says so
  /// with one key, because only it can see that there is no item; the player's
  /// own flags (`canPlay`, `canPause`, skip) all read false here too, but so do
  /// they on a room that is on its TV input, which has a source.
  function noSource(player) {
    return root.metaFlag(player, "x2rock:noSource")
  }

  function hasTvInput(player) {
    return root.metaFlag(player, "x2rock:hasTvInput")
  }

  /// Whether the household has UPnP switched off, which refuses everything
  /// x2rock does over SOAP: the queue, the TV input switch, night sound and
  /// speech enhancement as writes, adding to the queue from search. The
  /// household's switch, so every room says the same; absent from an older
  /// daemon, which reads as on and offers everything as before.
  function upnpOff(player) {
    return root.metaFlag(player, "x2rock:upnpOff")
  }
  readonly property bool householdUpnpOff: {
    for (var i = 0; i < root.rooms.length; i++)
      if (root.upnpOff(root.rooms[i])) return true
    return false
  }

  /// Whether the TV glyph does anything: a TV input to switch to, and UPnP to
  /// switch it over. The glyph itself still shows on a room that is already on
  /// its TV input, lit, because that is news whether or not it can be pressed.
  function canSwitchToTv(player) {
    return root.hasTvInput(player) && !root.upnpOff(player)
  }

  // Whether the thumbs mean anything on this row. The daemon publishes whether
  // the current item carries a real service track id - the CLI's own first
  // gate for `rate`, and the one thing about rateability that is knowable on
  // the LAN: a Live broadcast, a play-url stream and the TV input have no id
  // at all. What it cannot say is whether the *service* publishes ratings, so
  // a thumb can still fail on Spotify; that answer costs the internet round
  // trip pressing the button already pays for.
  function rateable(player) {
    return root.transportAvailable(player) && root.metaFlag(player, "x2rock:hasTrackId")
  }

  /// Whether what is playing is a live stream - internet radio, and anything
  /// else the player resolves continuously rather than as an item. Strictly
  /// `=== true`, like the other flags: an older daemon sends no such key, and
  /// undefined must read as "no" rather than mark every room a station.
  function isLiveStream(player) {
    return root.metaFlag(player, "x2rock:isLiveStream")
  }

  /// The station behind a live stream, when the title is not already it.
  ///
  /// Empty for everything else, including a station whose name *is* the title -
  /// TuneIn has no track, so the name on the line above is already the station
  /// and repeating it says nothing. Sonos Radio is the case this exists for: it
  /// names the track and leaves the station only in the container, so without
  /// this the row says "Intervallo (from \"Veruschka\") (II)" and never says
  /// what it is playing on.
  function stationOf(player) {
    var name = player && player.metadata ? player.metadata["x2rock:stationName"] : ""
    return String(name || "")
  }

  /// A live stream's own "now playing" text, or "" when it has none.
  ///
  /// The daemon already trims it and sends "" for blank - a station between
  /// titles emits a few spaces - so this is only the read.
  function streamInfoOf(player) {
    if (!player || !player.metadata) return ""
    return String(player.metadata["x2rock:streamInfo"] || "").trim()
  }

  /// What follows the title on a room's second line: the artist where there is
  /// one, else the stream's own headline where it says something the title does
  /// not.
  ///
  /// A `play-url` stream has no artist and a title that is often just the
  /// stream host, so without this the row reads `ice1.somafm.com` while the
  /// station is announcing a track by name.
  ///
  /// Filtered against the title rather than shown whenever present. In this
  /// household the two never appear together - Kitchen and Guest TV send a full
  /// `currentItem` and no stream info at all - but that is an observation about
  /// two services, not a rule, and a station that puts the same text in both
  /// would otherwise say it twice. Only text the title does not already contain
  /// is worth a second line. Untested against hardware that sends both: nothing
  /// here produces it, so this follows the Android TV app rather than something
  /// seen.
  ///
  /// **Never split it.** `Artist - Title` is an Icecast convention, not a
  /// format - a station may equally put a show name or a slogan there - and
  /// splitting on the hyphen invents an artist wherever it happens to land.
  function trackSuffix(player) {
    if (!player) return ""
    if (player.trackArtist) return String(player.trackArtist)
    var info = root.streamInfoOf(player)
    if (!info) return ""
    var title = String(player.trackTitle || "").trim().toLowerCase()
    return title.indexOf(info.toLowerCase()) !== -1 ? "" : info
  }

  /// The station's name, wherever the daemon put it.
  ///
  /// Usually its own field. For a `play-url` stream the field is empty and the
  /// *title* is the station - the stream host - because the daemon drops the
  /// name when it would only repeat the line above. So the fallback is not a
  /// guess: an empty station on something known to be a live stream means the
  /// title is carrying it.
  function stationLabel(player) {
    var named = root.stationOf(player)
    if (named) return named
    return root.isLiveStream(player) ? String(player.trackTitle || "") : ""
  }

  /// The room's now-playing line: the most specific thing known about what is
  /// sounding, with the station left to the line underneath.
  ///
  /// For a `play-url` stream that inverts what the fields are called. `title`
  /// is `ice1.somafm.com` and the only word about the music is the stream's own
  /// headline, so the headline is promoted here and the host demoted to
  /// [`stationLabel`] - the station named once, below, like every other stream.
  /// A stream that carries a real track keeps the ordinary shape: its title
  /// stays on top and its station is already a field of its own.
  function nowLine(player) {
    if (player && root.playFailedIn === player.identity) return root.playFailedText
    // Nothing loaded: say so, as the Sonos app does, rather than an empty line
    // that hides the mark with it.
    if (root.noSource(player)) return "No content"
    if (!player) return ""
    // Why it is silent, from the daemon, which clears it once anything plays.
    var failed = player.metadata ? String(player.metadata["x2rock:playbackError"] || "") : ""
    if (failed) return failed
    if (!root.stationOf(player) && root.isLiveStream(player)) {
      var info = root.streamInfoOf(player)
      if (info) return info
    }
    var title = String(player.trackTitle || "")
    if (!title) return root.stationOf(player)
    var suffix = root.trackSuffix(player)
    return title + (suffix ? " — " + suffix : "")
  }

  /// Which mark a picker row earns, or "" for the rows that earn none.
  ///
  /// This cannot ask the question the room row asks: the daemon's flag
  /// describes what is *playing*, and a row is a thing that is not. The three
  /// sources share field names but not vocabularies, because each passes
  /// through what its own origin called the item:
  ///
  /// - `search` and `browse` carry SMAPI's `itemType`, where a station is
  ///   `stream`. Verified against TuneIn on 2026-09-01.
  /// - `favorites` say **`STREAM`**, in capitals. Verified 2026-09-01 against a
  ///   Virgin Radio UK station saved from the Sonos app - the first favorite
  ///   this household has had. Note this was *predicted wrong*: the guess was
  ///   the DIDL-Lite class `object.item.audioItem.audioBroadcast`, and the mark
  ///   appears anyway only because the comparison lowercases first. The
  ///   `audiobroadcast` clause below is now untested rather than reasoned -
  ///   kept because some other service may well answer that way, but nothing
  ///   here has ever seen it.
  /// - `bookmarks` carries whatever x2rock stored, which is `stream` for a kept
  ///   station and so needs nothing of its own.
  ///
  /// An audiobook is `AUDIOBOOK` from a favorite and `chapter.audiobook` from
  /// a playing Audible track, both verified 2026-09-01, so that one matches on
  /// a substring where the others match whole.
  ///
  /// `program` takes the antenna too, added 2026-09-18 after a favorite saved
  /// from the Sonos app - one person's iHeartRadio "Favorites Radio", a
  /// `custom_radio.favorites-…` - listed as a `PROGRAM` and drew no mark. It is
  /// a station in every way that matters: continuous, no end, nothing to seek.
  /// Radio Paradise's channels and iHeartRadio's artist stations carry the same
  /// type, so all three now read alike. The *word* on the row stays `program`,
  /// which is the service's own vocabulary and overridable as `kindProgram`;
  /// the glyph is what says "this does not end".
  ///
  /// A podcast *show* is `show`, and gets the microphone. Its episodes are
  /// typed `track` - identical to a song, with nothing on the row telling them
  /// apart - so the show is the only honest place to mark. It is also the row
  /// someone actually chooses from; the episodes below inherit the context by
  /// being where you already are.
  ///
  /// Unknown reads as "": an unmarked station is a smaller wrong than a marked
  /// album, and a service typing things this file has never seen gets no mark
  /// rather than a guessed one.
  function markFor(item) {
    var kind = String((item && item.type) || "").toLowerCase()
    if (kind === "stream" || kind === "program" || kind.indexOf("audiobroadcast") !== -1)
      return root.glyphs.radio
    if (kind === "show")
      return root.glyphs.podcast
    // Substring rather than equality: a favorite says AUDIOBOOK and a playing
    // Audible track says chapter.audiobook, and both are the same answer.
    if (kind.indexOf("audiobook") !== -1)
      return root.glyphs.audiobook
    return ""
  }

  Process { id: tvProc }

  function switchToTv(room) {
    if (tvProc.running) return
    root.focusedName = room
    tvProc.command = [root.command, "tv", "-r", room]
    tvProc.running = true
  }

  // No MPRIS field carries a track's rating - the daemon cannot know one at
  // all, since only a SMAPI call to the *service* answers it and the daemon
  // is LAN-only by design (see docs/architecture.md). So this fires and, on
  // refusal, only warns to the journal - the same choice `soundbarProc` makes
  // for the same reason: there is no rating indicator drawn anywhere here to
  // snap back from, so a quieter failure is not a worse one.
  //
  // Shown whenever `transportAvailable` is - the same gate play/pause/skip
  // use - not because every track there is rateable (most are not: only a
  // Pandora-shaped radio feature offers this, and never a Live broadcast),
  // but because knowing which one *is* would need the same internet call
  // this function makes, and paying for it on every track change just to
  // decide whether to draw a button costs more than a button that sometimes
  // answers "nothing rateable is playing."
  Process {
    id: rateProc
    onExited: function(code) {
      if (code !== 0) console.warn("x2rock: rate failed, code " + code)
    }
  }

  function rateTrack(player, up) {
    // Takes the player, not its name, so it can gate the way togglePlay does,
    // and on the same thing the thumbs themselves are shown by: the u/d keys
    // must not reach past a hidden thumb to spawn a `rate` that fails.
    if (!root.rateable(player)) return
    if (rateProc.running) return
    root.focusedName = player.identity
    rateProc.command = [root.command, "rate", up ? "up" : "down", "-r", player.identity]
    rateProc.running = true
  }

  // The daemon publishes each group's rooms as x2rock:members, because MPRIS
  // describes one player and cannot say that player is really several speakers.
  function membersOf(player) {
    var members = player && player.metadata ? player.metadata["x2rock:members"] : null
    return (members && members.length) ? members : []
  }

  // Rooms in the household, not players on the bus: a grouped household
  // publishes fewer players than it has speakers.
  readonly property int totalRooms: {
    var count = 0
    for (var i = 0; i < rooms.length; i++) {
      var members = membersOf(rooms[i])
      count += members.length > 0 ? members.length : 1
    }
    return count
  }

  // One group holding every room. Counting members rather than players is what
  // separates this from a household that simply has one speaker in it.
  readonly property bool partying: rooms.length === 1 && totalRooms > 1

  Process { id: partyProc }

  // Party from whichever room was clicked: that room hosts, everyone joins it
  // and plays what it plays. Once everyone is in, the same button ends it.
  function toggleParty(room) {
    if (partyProc.running) return
    root.focusedName = room
    partyProc.command = root.partying
      ? [root.command, "party", "off"]
      : [root.command, "party", "-r", room]
    partyProc.running = true
  }

  // Grouping needs no CLI read: x2rock:members already says which rooms each
  // group holds, so the lists below are bound straight to MPRIS state. That
  // also means they correct themselves - regrouping republishes the players,
  // and the bindings follow - rather than needing a refresh after every change.
  property string groupingFor: ""

  /// Every room in the household, whichever group it currently sits in.
  readonly property var allRooms: {
    var names = []
    for (var i = 0; i < rooms.length; i++) {
      var members = membersOf(rooms[i])
      if (members.length === 0 && rooms[i].identity) members = [rooms[i].identity]
      for (var j = 0; j < members.length; j++)
        if (names.indexOf(members[j]) === -1) names.push(members[j])
    }
    return names.sort()
  }

  /// The rooms grouped with the one being edited, found by membership rather
  /// than by name: grouping renames a group after its coordinator, so the
  /// player called "Kitchen" may not be there after the next change.
  /// The player whose group is being edited, found once. Five things below
  /// want it, and each used to walk `rooms` for itself - on every metadata
  /// signal, which now includes every volume tick, and even with the panel
  /// closed, where the scan can only end in nothing.
  readonly property var groupingPlayer: {
    if (groupingFor === "") return null
    for (var i = 0; i < rooms.length; i++)
      if (membersOf(rooms[i]).indexOf(groupingFor) !== -1) return rooms[i]
    return null
  }

  readonly property var groupingMembers: {
    var members = membersOf(groupingPlayer)
    if (members.length) return members
    return groupingFor === "" ? [] : [groupingFor]
  }

  /// One width for all three things a volume label says - a percentage, the
  /// mute glyph, the fixed-volume word - because the slider beside it is sized
  /// from whatever the label leaves, and a label that changed width would give
  /// each row a slider of its own length. The same reason the mode glyphs are
  /// held rather than collapsed; this is the other half of it. It also keeps
  /// the glyph from resizing the slider under the cursor when a muted one is
  /// pressed.
  ///
  /// Measured once for the popup rather than per row: every row draws the same
  /// three strings in the same font.
  readonly property real volumeLabelWidth:
    Math.max(volumeWidest.width, volumeMute.width, volumeFixed.width)
  readonly property font volumeLabelFont: Qt.font({
    family: root.bar ? root.bar.fontFamily : "",
    pixelSize: Style.font.caption,
  })
  TextMetrics { id: volumeWidest; font: root.volumeLabelFont; text: "100" }
  TextMetrics { id: volumeMute; font: root.volumeLabelFont; text: root.glyphs.mute }
  TextMetrics { id: volumeFixed; font: root.volumeLabelFont; text: root.strings.fixedVolume }

  /// How a volume reads, wherever one is drawn: the word where the level is
  /// set on an amplifier this cannot reach, the glyph where the room is muted,
  /// the percentage otherwise. Written once because the room rows and the
  /// grouping panel's member rows both draw it, and two copies had already
  /// drifted apart over which of them pinned its width.
  function volumeCaption(fixed, muted, level) {
    if (fixed) return root.strings.fixedVolume
    return muted ? root.glyphs.mute : Math.round(level * 100)
  }

  /// And how its slider reads: gone where nothing can move it, dimmed where the
  /// room is muted - still draggable there, since the set unmutes.
  function volumeDim(fixed, muted) {
    return fixed ? 0 : (muted ? 0.45 : 1)
  }

  /// One of the daemon's member-aligned arrays, or `[]` unless it pairs one for
  /// one with the members - a half-published list would pair a level or a flag
  /// with the wrong room, which is worse than showing none.
  function memberArray(key) {
    var list = groupingPlayer && groupingPlayer.metadata
      ? groupingPlayer.metadata[key] : null
    return list && list.length === groupingMembers.length ? list : []
  }

  /// A member-aligned array, read by room rather than by index.
  function memberValue(list, room, fallback) {
    var at = groupingMembers.indexOf(room)
    return at >= 0 && list.length > at ? list[at] : fallback
  }

  /// The room whose player the group is: its identity, so the row that would
  /// have it "leave" its own group can be left out. Removing the coordinator is
  /// not something the CLI will do.
  readonly property string groupingCoordinator:
    groupingPlayer ? (groupingPlayer.identity || "") : ""

  readonly property var groupingOthers: {
    var out = []
    for (var i = 0; i < allRooms.length; i++)
      if (groupingMembers.indexOf(allRooms[i]) === -1) out.push(allRooms[i])
    return out
  }

  // A room on its own is not a group to list the members of, so the panel
  // draws none - and the keyboard has to count the same rows the eye does.
  readonly property var groupingShownMembers: groupingMembers.length > 1
    ? groupingMembers : []
  readonly property int groupingRowCount: groupingShownMembers.length + groupingOthers.length

  /// The panel's cursor, over the rows as drawn: members first, then the
  /// rooms that could join them. Hovering moves it too, so there is one
  /// cursor rather than one per input device.
  property int groupingIndex: 0

  function groupingRoomAt(at) {
    if (at < 0 || at >= groupingRowCount) return ""
    return at < groupingShownMembers.length
      ? groupingShownMembers[at]
      : groupingOthers[at - groupingShownMembers.length]
  }

  function groupingIsMember(at) {
    return at >= 0 && at < groupingShownMembers.length
  }

  function moveGroupingIndex(step) {
    if (groupingRowCount === 0) return
    root.groupingIndex = Math.max(0, Math.min(groupingRowCount - 1, groupingIndex + step))
  }

  // Enter does what clicking the row does: a member leaves, an outsider
  // joins. The coordinator is the group, so it has no leave target and the
  // key has nothing to do on it either.
  function activateGroupingRow() {
    var room = groupingRoomAt(groupingIndex)
    if (!room) return
    if (!groupingIsMember(groupingIndex)) return joinRoom(room)
    if (room !== groupingCoordinator) partRoom(room)
  }

  /// What a grouped room's slider shows: what was asked for until the player
  /// says otherwise.
  function groupingLevelOf(room) {
    var pending = root.pendingVolumes[room]
    if (pending !== undefined) return pending
    return memberValue(groupingVolumes, room, 0) / 100
  }

  // The same 2% step the scroll gesture and the popup's arrows use. Only
  // members have a level of their own; a room outside the group has none.
  function nudgeGroupingVolume(step) {
    if (!groupingIsMember(groupingIndex)) return
    var room = groupingRoomAt(groupingIndex)
    setRoomVolume(room, Math.max(0, Math.min(1, groupingLevelOf(room) + step)))
  }

  QtObject {
    id: groupingOwner
    function close() { root.closeGrouping() }
  }

  Process { id: groupingProc }

  function openGrouping(room) {
    root.focusedName = room
    root.groupingIndex = 0
    root.groupingFor = room
    root.popupOpen = false
  }

  /// The one way out, for Escape and click-away alike, so an optimistic
  /// slider value does not outlive the panel it was dragged in.
  function closeGrouping() {
    root.groupingFor = ""
    pendingVolumesTimer.stop()
    root.pendingVolumes = ({})
  }

  /// Bring one room into this group.
  function joinRoom(room) {
    if (groupingProc.running) return
    groupingProc.command = [root.command, "group", room, "-r", root.groupingFor]
    groupingProc.running = true
  }

  /// Each grouped room's own volume, aligned with groupingMembers. Published
  /// by the daemon off playerVolume events, so these follow someone turning a
  /// speaker up from the Sonos app rather than needing a re-read.
  /// Each grouped room's own level. The levels regardless of mute where the
  /// daemon sends them, since a muted member's heard volume is zero and its
  /// handle belongs where it will come back; the mute-zeroed list is the
  /// fallback for an older daemon. Decimal strings, not numbers: see the
  /// daemon's note on why an array of ints does not survive the trip into QML.
  readonly property var groupingVolumes: {
    var levels = memberArray("x2rock:memberVolumeLevels")
    if (!levels.length) levels = memberArray("x2rock:memberVolumes")
    return levels.map(function (level) { return Number(level) || 0 })
  }

  /// Each grouped room's mute, and its fixed-volume flag, aligned with the
  /// members as the levels are. Sent as strings for the same reason.
  ///
  /// Mute is the only thing that tells a muted member from one turned down. A
  /// fixed volume is a Port feeding an amplifier, which the CLI refuses to set
  /// - so a live slider there would hold the handle where it was dropped until
  /// the pending backstop gave up, then snap back.
  function memberFlags(key) {
    return memberArray(key).map(function (flag) { return String(flag) === "true" })
  }

  readonly property var groupingMuted: memberFlags("x2rock:memberMuted")
  readonly property var groupingFixed: memberFlags("x2rock:memberFixedVolume")

  function memberIsMuted(room) {
    return memberValue(groupingMuted, room, false)
  }

  function memberIsFixed(room) {
    return memberValue(groupingFixed, room, false)
  }

  // What a slider was just dragged to, per room, until the player confirms it.
  //
  // PanelSlider puts its handle back on the bound value the moment it is
  // released, which for the popup's own slider is instant because that writes
  // MPRIS directly. This one goes out through the CLI and back as an event, and
  // in that gap the handle would snap to the old level and then jump again -
  // reading as "the change did not take". So the asked-for value stands until
  // the real one catches up.
  property var pendingVolumes: ({})

  // A backstop only: a value normally stops being pending the moment the player
  // reports it, below. This catches a command that failed outright, so a slider
  // cannot sit forever showing something the speaker never accepted.
  Timer {
    id: pendingVolumesTimer
    interval: 6000
    onTriggered: root.pendingVolumes = ({})
  }

  /// Let go of a pending level once the player confirms it, so the slider is
  /// following the speaker again rather than its own optimism.
  onGroupingVolumesChanged: {
    var keep = {}
    var settled = false
    for (var room in pendingVolumes) {
      var at = groupingMembers.indexOf(room)
      var reported = (at >= 0 && at < groupingVolumes.length) ? groupingVolumes[at] / 100 : -1
      if (Math.abs(reported - pendingVolumes[room]) < 0.005) {
        settled = true
        continue
      }
      keep[room] = pendingVolumes[room]
    }
    if (settled) pendingVolumes = keep
  }

  /// Volume has its own process: a slider should not be dropped because a
  /// grouping command happens to be in flight, nor hold one up.
  ///
  /// A Process already running ignores a new `command`, so releasing a second
  /// slider while the first is in flight would lose it outright - and the
  /// optimistic value would then sit until the backstop expired, showing
  /// exactly the "it did not take" flicker this is all meant to prevent. So the
  /// latest request per room waits its turn instead.
  property var queuedVolumes: ({})

  Process {
    id: roomVolumeProc
    onExited: root.sendNextVolume()
  }

  function sendNextVolume() {
    if (roomVolumeProc.running) return
    for (var room in root.queuedVolumes) {
      var level = root.queuedVolumes[room]
      var rest = {}
      for (var other in root.queuedVolumes) if (other !== room) rest[other] = root.queuedVolumes[other]
      root.queuedVolumes = rest
      roomVolumeProc.command = [root.command, "vol", String(Math.round(level * 100)),
                                "--player", "-r", room]
      roomVolumeProc.running = true
      return
    }
  }

  /// One room's own level, not the group's. Absolute, because a slider knows
  /// where it is - the same reasoning as the popup's group slider.
  function setRoomVolume(room, level) {
    // The one place a member's level is staged and sent, so the one place the
    // refusal has to be known: the CLI will not set a fixed volume, and a
    // refusal leaves the optimistic level standing until the backstop clears
    // it - taking every other room's pending level with it. The sliders and
    // the arrow keys withdraw themselves as the visible half of this.
    if (root.memberIsFixed(room)) return
    // A fresh object, not the same one mutated: assigning an unchanged
    // reference back does not count as a change in QML, so the sliders would
    // never see it and would snap to the old level while the command was still
    // in flight - which is exactly what this exists to prevent.
    var pending = {}
    for (var key in root.pendingVolumes) pending[key] = root.pendingVolumes[key]
    pending[room] = level
    root.pendingVolumes = pending
    pendingVolumesTimer.restart()

    // Latest wins per room: an older level for the same slider is worthless.
    var queued = {}
    for (var other in root.queuedVolumes) queued[other] = root.queuedVolumes[other]
    queued[room] = level
    root.queuedVolumes = queued
    root.sendNextVolume()
  }

  /// Send one room back out on its own.
  function partRoom(room) {
    if (groupingProc.running) return
    groupingProc.command = [root.command, "ungroup", room]
    groupingProc.running = true
  }

  /// Whether the members sit at different levels - the one case the Sonos app
  /// offers "Normalize Group Volume" for. Read off the levels the sliders show,
  /// pending ones included, so a drag brings the button up and a press puts it
  /// away without waiting on the daemon. A fixed-volume member has no level to
  /// even out, and with no aligned levels there is nothing to judge.
  readonly property bool groupingUneven: {
    if (groupingShownMembers.length < 2 || groupingVolumes.length === 0) return false
    var first = -1
    for (var i = 0; i < groupingMembers.length; i++) {
      var room = groupingMembers[i]
      if (memberIsFixed(room)) continue
      var level = Math.round(groupingLevelOf(room) * 100)
      if (first === -1) first = level
      else if (level !== first) return true
    }
    return false
  }

  Process { id: normalizeProc }

  /// Every member to the group's own level, through `vol normalize`. The group
  /// level is the rounded average of the members, so it is where they all land,
  /// and the sliders are staged there for the same reason a drag is.
  function normalizeGroup() {
    if (!groupingUneven || normalizeProc.running) return
    var level = volumeLevelOf(groupingPlayer)
    var pending = {}
    for (var key in root.pendingVolumes) pending[key] = root.pendingVolumes[key]
    for (var i = 0; i < groupingMembers.length; i++)
      if (!memberIsFixed(groupingMembers[i])) pending[groupingMembers[i]] = level
    root.pendingVolumes = pending
    pendingVolumesTimer.restart()
    normalizeProc.command = [root.command, "vol", "normalize", "-r", root.groupingFor]
    normalizeProc.running = true
  }

  // The queue, like favorites, is something MPRIS cannot carry: it describes one
  // track, not the list around it. So the list comes from the CLI, read when the
  // view is opened and again after every edit this widget makes - never on a
  // timer.
  //
  // It also re-reads when `x2rock:queueVersion` moves, and that binding is
  // live. A comment here used to say the field "is always empty" - true of the
  // players, which send no version on this firmware, and no longer true of
  // x2rock: the daemon stopped reading `playbackStatus.queueVersion` and now
  // fills it from UPnP `update_id()` in `RoomPlayer::refresh_queue_version`.
  // Measured 2026-09-09: `20` on one household, `7` on another.
  //
  // What it corrects itself *against* is narrower than "any edit". The daemon
  // refreshes the version only inside its `playback:1` arm, so an edit made
  // elsewhere is noticed when the next playback event arrives rather than when
  // the edit lands. Whether a queue edit alone produces such an event is
  // **untested** - settling it means mutating a real queue, and the only
  // appendable sources here are radio stations, which do not append cleanly
  // enough to undo. So reopening the panel is still the refresh to rely on, and
  // this is the one that usually gets there first.
  property string queueFor: ""
  property var queueItems: []
  // A `queue --json` process is launched for one room, but its reply arrives
  // later - and the view may have switched rooms or closed by then. The guard
  // the other LAN processes use (`serviceResultsFor`) is a room name; a name
  // alone cannot tell a reply for a room from a *stale* reply for the same room
  // reopened, so this counts opens and closes instead. `loadQueue` stamps the
  // in-flight process with the generation it was launched under; a reply whose
  // stamp no longer matches is discarded rather than shown under whoever is
  // looking now - which is how an unfinished room-A fetch ended up populating
  // room B's panel, with A's positions then quoted into B's edits.
  property int queueGeneration: 0
  property int queueLoadingGen: -1
  // A reply longer than this is treated as a failure, not parsed: `queue`,
  // `search` and `browse` output is bounded on the x2rock side (capped item
  // counts, clipped fields), so anything near this never came from a healthy
  // run, and `JSON.parse` on it would be the one place the widget copies an
  // unbounded string.
  readonly property int maxReplyBytes: 8 * 1024 * 1024
  // The `UpdateID` the list on screen was read at - `version` in `queue
  // --json`. Every move and remove quotes it, so an edit worked out on rows
  // that have since renumbered is refused by the player rather than applied
  // to whatever now sits at that position; the refusal re-reads the list.
  property string queueListVersion: ""
  property int queueTotal: 0
  property string queueStatus: ""

  readonly property var queueRoom: {
    for (var i = 0; i < rooms.length; i++)
      if (rooms[i].identity === queueFor) return rooms[i]
    return null
  }

  readonly property string queueVersion: {
    var player = queueRoom
    if (!player || !player.metadata) return ""
    return String(player.metadata["x2rock:queueVersion"] || "")
  }

  // Re-read when the version moves, but only while the view is open: a queue
  // nobody is looking at is not worth a process.
  onQueueVersionChanged: if (queueFor !== "") loadQueue()

  Process {
    id: queueProc
    onExited: function(code) {
      // Only the room this reply was for may write its status; a reply the view
      // has moved past is handled by `resyncQueue`, not by its exit code.
      if (root.queueLoadingGen === root.queueGeneration) {
        if (code !== 0) root.queueStatus = root.strings.queueError
      }
      // Deferred, not called here: `onExited` and `onStreamFinished` can land in
      // either order, and re-reading now would reset the stamp before the other
      // handler has read it. `Qt.callLater` runs once the current pass is done.
      Qt.callLater(root.resyncQueue)
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        // The reply is for a room the view has since left or switched away from:
        // showing A's rows under room B would quote A's positions into B's
        // edits. Discard it; `resyncQueue` fetches whatever is open now.
        if (root.queueLoadingGen !== root.queueGeneration) return
        // An unreachable player leaves stdout empty. That is not an empty
        // queue, and whichever of this and onExited runs first, the error it
        // sets must be the word that stands.
        if (!text || text.trim() === "") return
        if (text.length > root.maxReplyBytes) {
          root.queueStatus = root.strings.queueError
          return
        }
        var parsed
        try {
          parsed = JSON.parse(text)
        } catch (e) {
          root.queueStatus = root.strings.queueError
          return
        }
        root.queueItems = parsed.items || []
        root.queueTotal = parsed.total || 0
        root.queueListVersion = parsed.version ? String(parsed.version) : ""
        root.queueStatus = root.queueItems.length > 0 ? "" : root.strings.nothingQueued
        // Only the first list after opening places the cursor - a reload from
        // a version bump must not drag it out from under whoever is scrolling.
        if (root.queueIndex < 0) {
          root.queueIndex = 0
          for (var i = 0; i < root.queueItems.length; i++)
            if (root.queueItems[i].current === true) root.queueIndex = i
        }
      }
    }
  }

  /// An edit re-reads the list itself rather than waiting for a version bump.
  ///
  /// The reason recorded here was that `x2rock:queueVersion` "is empty and stays
  /// empty", because the daemon took it from `playbackStatus.queueVersion` and
  /// these players send no such field - not in `getPlaybackStatus` and not in an
  /// event (checked 2026-09-01 by forcing a real pause and a real play). That
  /// hole was later filled on the daemon side, from UPnP rather than from the
  /// event, so the field does carry a version now and
  /// `onQueueVersionChanged` does fire.
  ///
  /// This re-read stays anyway, and not merely from caution: the version is
  /// refreshed only when a `playback:1` event arrives, which is not something an
  /// edit can count on. Re-reading after an edit this widget made needs no event
  /// at all, so it is the faster and the surer of the two.
  ///
  /// That is not cosmetic. The rows carry **positions**, so acting on a stale
  /// list removes or moves the wrong track - which is exactly what happened
  /// when a queue was added to twice and then edited.
  Process {
    id: queueEditProc
    onExited: function(code) {
      if (code !== 0) root.queueStatus = root.strings.queueError
      root.loadQueue()
    }
  }

  function loadQueue() {
    if (root.queueFor === "" || queueProc.running) return
    if (root.queueItems.length === 0) root.queueStatus = root.strings.loading
    // Stamp the run with the generation it belongs to, so its reply can be told
    // from one for a room since switched away from.
    root.queueLoadingGen = root.queueGeneration
    queueProc.command = [root.command, "queue", "--json", "-r", root.queueFor]
    queueProc.running = true
  }

  // Fetch whatever room is open now, if the last launched read was for an older
  // generation and the process is free. Run deferred from the queue process's
  // handlers: a room switched or closed while a read was in flight cannot start
  // its own read (the process was busy), so the finishing read starts it.
  function resyncQueue() {
    if (queueProc.running) return
    if (root.queueFor !== "" && root.queueLoadingGen !== root.queueGeneration)
      root.loadQueue()
  }

  function openQueue(room) {
    root.focusedName = room
    // A new thing to look at: bump the generation so any reply still in flight
    // for the last one is discarded rather than shown here.
    root.queueGeneration += 1
    // Not yet placed: the first list to arrive puts it on the playing track.
    root.queueIndex = -1
    root.queueItems = []
    root.queueTotal = 0
    root.queueListVersion = ""
    root.queueStatus = root.strings.loading
    root.queueFor = room
    root.popupOpen = false
    root.loadQueue()
  }

  function closeQueue() {
    // Bump too, so a reply arriving after the panel is gone is discarded.
    root.queueGeneration += 1
    root.queueFor = ""
    root.queueItems = []
  }

  /// Jump to a queue position. `play N` handles making the queue the source
  /// first, which it is not after a radio stream.
  function playTrack(index) {
    if (queueEditProc.running) return
    queueEditProc.command = [root.command, "play", String(index), "-r", root.queueFor]
    queueEditProc.running = true
    root.closeQueue()
    root.backToRooms()
  }

  function queueEdit(args) {
    if (queueEditProc.running) return
    var at = root.queueListVersion !== "" ? ["--at", root.queueListVersion] : []
    queueEditProc.command = [root.command, "queue"].concat(args).concat(at).concat(["-r", root.queueFor])
    queueEditProc.running = true
  }

  /// A browse row's second line: its kind, and whatever the service offered as
  /// a description. Not the service name - the title bar already says it.
  ///
  /// **A container that only opens shows no kind.** The `\u203a` at the end of the row
  /// already says "somewhere to go", and the word underneath would be the
  /// service's own jargon rather than anything a person wants: TuneIn types
  /// every one of its featured sections `container`, so its root read
  /// "iHeartRadio / container", and iHeartRadio types one of its own
  /// `favorites`. Both are implementation words that leaked to the surface.
  /// A *playable* row keeps its kind, because "stream" or "album" is a real
  /// answer to what pressing it will do - and that includes an album or a
  /// playlist, which plays whole.
  function browseSubtitle(item) {
    var parts = []
    if (item.type && (!item.container || root.playsWhole(item)))
      parts.push(root.kindLabel(item.type, String(item.type).toLowerCase()))
    if (item.description) parts.push(String(item.description))
    return parts.join(" · ")
  }

  function favoriteSubtitle(favorite) {
    var parts = []
    // A kind nobody has named still reads as itself rather than vanishing.
    if (favorite.type)
      parts.push(root.kindLabel(favorite.type, String(favorite.type).toLowerCase()))
    // The artist, where the hit has one. This is the line that tells four rows
    // reading "Moon River" apart, which a merged search makes the common case
    // rather than a curiosity: the same song title comes back from every
    // service at once.
    //
    // Capped, because this is not always an artist. A service puts whatever it
    // likes here - a station's whole blurb, a Norwegian programme synopsis -
    // and the subtitle is one elided line, so an uncapped one pushes the service
    // name off the end of it. The brand is the part that cannot be guessed back.
    if (favorite.description) {
      var by = String(favorite.description)
      parts.push(by.length > 40 ? by.slice(0, 39) + "…" : by)
    }
    // Service names are brands; they stay as the service spells them.
    if (favorite.service) parts.push(favorite.service)
    return parts.join(" · ")
  }

  // Every glyph the widget draws, and the sizes and lines that can be turned
  // off, all overridable from this widget's shell.json entry.
  //
  // This matters more than it looks: the plugin is installed by copying over
  // the previous one, so editing this file is a customization that does not
  // survive the next update. shell.json does survive, which is where a
  // customized look belongs. See README.md in this directory for every key.
  readonly property var defaultGlyphs: ({
    "speaker": "󰓃",
    "play": "󰐊",
    "pause": "󰏤",
    "previous": "󰒮",
    "next": "󰒭",
    "repeat": "󰑖",
    "repeatOne": "󰑘",
    "shuffle": "󰒝",
    // The two the Sonos app puts in front of a room on its TV input, where it
    // offers no transport at all. Same Material Design set as the rest:
    // nf-md-weather_night (U+F0594) and nf-md-account_voice (U+F05CB).
    "nightSound": "󰖔",
    "speech": "󰗋",
    // Beside a muted room's slider, where its percentage would be. The Sonos
    // app dims the slider and marks it rather than dropping it to zero, so the
    // level the room comes back at stays readable. nf-md-volume_mute (U+F075F),
    // the same Material Design set as the rest.
    "mute": "󰝟",
    // The button that opens the picker. Named `music` rather than `favorites`
    // because the picker stopped being only favorites: it is the household's
    // favorites, this machine's kept items, a service's own containers and a
    // search, and a person pressing it is asking for music rather than for a
    // list. `glyphs.favorites` still works - it is a documented setting and
    // breaking it to rename a key would be a poor trade.
    //
    // nf-md-music (U+F075A): two beamed quavers, from the same Material Design
    // set as every other glyph here. Plain `♪` (U+266A) was tried first, to
    // avoid depending on a patched font - but the dependency was already there,
    // since all but two of the glyphs below are Nerd Font icons and the
    // widget draws boxes without one. Avoiding it for this one button bought
    // nothing and cost a per-character font fallback, because JetBrainsMono
    // Nerd Font has no U+266A: the note came from Adwaita or Liberation
    // instead, at a different weight from its neighbours.
    //
    // `♪` remains the right answer for a bar whose font is *not* patched, which
    // is what `glyphs.music` is for.
    "music": "󰝚",
    "party": "◉",
    "group": "󰌷",
    "ungroup": "󰌸",
    // nf-md-sync (U+F04E6), the circular arrows the Sonos app draws beside its
    // group slider for the same action. Verified present in JetBrainsMono Nerd
    // Font with `fc-list ":charset=f04e6"`.
    "normalize": "󰓦",
    "tv": "󰠹",
    "queue": "󰲹",
    // nf-md-radio_tower (U+F043B), beside the name of anything the player is
    // resolving continuously rather than as an item. The tower rather than a
    // radio set: what it marks is a broadcast, not the receiver.
    "radio": "󰐻",
    // nf-md-stop (U+F04DB). Stands in for `pause` on a source that refuses to
    // be paused - see `stopRather` for which ones do and why it is not a
    // second button.
    "stop": "󰓛",
    // A microphone (nf-md-microphone, U+F036C) rather than the podcast icon
    // proper (nf-fa-podcast, U+F2CE), for two reasons. The podcast icon is
    // concentric waves and reads almost identically to `radio` at caption
    // size, and the two mark rows that sit beside each other in one list.
    // It is also Font Awesome where every other glyph here is Material
    // Design, which is the weight mismatch the `music` note below describes.
    "podcast": "󰍬",
    // An open book (nf-md-book_open_variant, U+F05DA) rather than headphones
    // (U+F02CB), which was the other legible candidate. The marks say what a
    // row *is*, not what plays it, and headphones beside the `speaker` glyph
    // already in this set would read as a device rather than a kind.
    "audiobook": "󰗚",
    // The picker's add-to-queue affordance. A plain "+" rather than a Nerd Font
    // icon: it is the one mark here that has to read as a *verb*, and every
    // font draws it.
    "add": "+",
    "remove": "󰅖",
    "moveUp": "󰅃",
    "moveDown": "󰅀",
    // nf-md-thumb_up (U+F0513) / nf-md-thumb_down (U+F0511), verified against
    // the JetBrainsMono Nerd Font this widget already depends on (rendered and
    // visually confirmed, 2026-09-12) rather than guessed from the name alone -
    // a wrong codepoint here is a silent box, not an error.
    "thumbsUp": "󰔓",
    "thumbsDown": "󰔑"
  })

  // Each key falls back on its own, so overriding one glyph does not mean
  // restating the rest.
  readonly property var glyphs: {
    var merged = {}
    for (var name in defaultGlyphs) merged[name] = defaultGlyphs[name]
    var chosen = setting("glyphs", null)
    if (chosen)
      for (var key in chosen)
        if (typeof chosen[key] === "string" && chosen[key].length > 0)
          merged[key] = chosen[key]
    // The old name for `music`, honoured after the merge so that a shell.json
    // written before the rename still gets the glyph it asked for.
    if (chosen && typeof chosen["favorites"] === "string" && chosen["favorites"].length > 0)
      merged["music"] = chosen["favorites"]
    return merged
  }

  // Cover tile size, in the same units as the rest of the widget's spacing.
  // The picker's tiles sit a little smaller, keeping their proportion to it.
  readonly property int artSize: Math.max(12, Number(setting("artSize", 38)) || 38)
  readonly property int pickerArtSize: Math.max(12, artSize - 4)

  // The x2rock binary. A name is looked up on PATH; give an absolute path for
  // an install that is not on the shell's PATH, which is not the same PATH an
  // interactive terminal has.
  readonly property string command: {
    var given = setting("command", "")
    return (typeof given === "string" && given.length > 0) ? given : "x2rock"
  }

  // Every word the widget shows, overridable from shell.json like the glyphs.
  //
  // Not i18n proper: Qt's own machinery wants a translator installed at
  // startup, which Quickshell does not do and Omarchy has no catalogues for -
  // its own shell has no qsTr at all, so a translated widget would sit in a bar
  // where every other widget is still English. These let a household do the
  // words itself, which also serves anyone who just wants them shorter.
  readonly property var defaultStrings: ({
    "playing": "playing",
    "paused": "paused",
    // Where a percentage would be on a room whose volume is set elsewhere -
    // line-level output into an amplifier, a Port. Short: it shares the row
    // with the name and the buttons.
    "fixedVolume": "fixed",
    "loading": "Loading…",
    "filterHint": "Type to filter",
    "noMatch": "No match",
    "noFavorites": "Nothing saved yet",
    "favoritesError": "Could not read favorites",
    // Searching a music service. %1 is the service's name, so a household that
    // points `searchService` somewhere else gets sentences that still read.
    "searchFor": "Search %1",
    // The merged search, where naming one service would be a lie. Two wordings
    // because "everywhere" and "the linked ones" are different promises.
    "searchEverywhere": "Search all services",
    "searchLinked": "Search linked services",
    "searching": "Searching…",
    // The + button'''s tooltip. A verb, because the glyph alone does not say
    // whether it adds here or plays next.
    "addToQueue": "Add to queue",
    // The chevron's tooltip on an album or a playlist, where pressing the row
    // itself plays it.
    "openContainer": "See what is in it",
    // A queue row the player holds no metadata for. Says whose silence it is.
    "untitledTrack": "(no title from the player)",
    "searchError": "Could not reach %1",
    // A merged search names no one service, so it cannot blame one either: the
    // CLI reports the services that timed out on stderr, which is not read here.
    "searchFailed": "Search failed",
    // On the right of a service heading, which is what opens that service's
    // whole answer. Not "More from Deezer": the heading's left says Deezer an
    // inch away, and the picker is narrow enough that repeating it crowds out
    // the service names that are actually long.
    "more": "More",
    // On a service in the index that has no account here. Deliberately not
    // "register": linking stores this machine's token, which buys search and
    // browse. What makes a service's tracks queue is the household holding its
    // own account, added in the Sonos app, and nothing here can do that.
    "link": "Link",
    // The second step a category heading offers, once its page is on screen and
    // the service still had rows beyond it. Says "all" because it means it -
    // bounded only by `searchCategoryAll`.
    "showAll": "Show all",
    // Category headings inside one service's results. Sonos standardised these
    // names, so a service's own id maps onto one of them; anything unrecognised
    // is shown as the service spelled it rather than forced into a bucket.
    // Keyed by the **category id**, which is not always the word Sonos shows:
    // the id is `tracks` and the app's heading is "Songs". Getting that wrong
    // shows the raw id, which is how it was caught.
    "kindArtists": "Artists",
    "kindTracks": "Songs",
    "kindAlbums": "Albums",
    "kindPlaylists": "Playlists",
    "kindStations": "Stations",
    "kindPodcasts": "Podcasts",
    // The Universal Search category, which a handful of services declare and
    // which means "whatever we found" rather than a kind of thing.
    "kindAll": "Everything",
    // Names what found nothing, because the note sits above the favorites and
    // bookmarks that may well have matched: a bare "Nothing found" at the top of
    // a list with a playable row under it is simply wrong. %1 is the service, or
    // the words for the merged tiers.
    //
    // A **new key** rather than a new meaning for `noResults`. Strings merge
    // from shell.json per key, so redefining that one would leave every
    // household that had overridden it - as the README invites - with its old
    // complete sentence at the top of the list, which is the exact row this
    // replaced. `noResults` stays for anyone still using it.
    "noResults": "Nothing found",
    "noResultsOn": "Nothing on %1",
    "everywhere": "any service",
    "linkedServices": "the linked services",
    // Walking a service's own containers. %1 in `up` is the place one level up
    // - the parent container's name, or the service's own at the top of the tree.
    // The row that opens the services index, which is also the index frame's
    // own name - so a service opened from it says "back to Services".
    "services": "Services",
    "recentlyPlayed": "Recently played",
    "noRecent": "Nothing played lately",
    // The note at the top of the index, saying what the list is for.
    "servicesHint": "Open a service to browse it, or link one that has no account here",
    // Where "up" lands from the index: the favorites and kept items it opened over.
    "pickerHome": "Back",
    "up": "← %1",
    "browseLoading": "Opening…",
    "browseError": "Could not open that",
    "playError": "Could not play %1",
    "browseEmpty": "Nothing here",
    "nothingQueued": "Nothing queued",
    "queueError": "Could not read the queue",
    "playingTogether": "Playing together",
    "playTogetherWith": "Play together with",
    "addAnother": "Add another",
    "everyRoomGrouped": "Every room is in this group.",
    "leave": "leave",
    "join": "join",
    "normalize": "normalize",
    // A fragment, in "12 of 70". Word order is the price of not building
    // real message templates for one phrase.
    "of": "of",
    // Sonos labels a favorite's content in English of its own - STREAM, ALBUM,
    // TRACK, PROGRAM, PLAYLIST - and that word is shown under the name. Without
    // these it would be the one English left in an otherwise translated widget.
    "kindStream": "stream",
    "kindAlbum": "album",
    "kindTrack": "track",
    "kindProgram": "program",
    "kindPlaylist": "playlist",
    // The switch tooltips, in both states: what the glyph does, or - once it
    // is lit - what it is already doing. Blank any of them to turn that
    // tooltip off entirely.
    "tooltipTv": "TV Input",
    "tooltipTvOn": "TV Input (current source)",
    "tooltipParty": "Party",
    "tooltipPartyOn": "Party (on)",
    "tooltipGroup": "Group",
    // Named as the Sonos app names them, so the two agree in front of someone
    // holding a phone in one hand and looking at the bar with the other.
    "tooltipNightSound": "Night Sound",
    "tooltipSpeech": "Speech Enhancement",
    // %1 is the size of the group the room is already in. A placeholder
    // rather than a fragment because this is the one phrase here where a
    // number sits mid-sentence, and languages disagree about where.
    "tooltipGroupOf": "Group (%1 rooms)"
  })

  readonly property var strings: {
    var merged = {}
    for (var name in defaultStrings) merged[name] = defaultStrings[name]
    var chosen = setting("strings", null)
    if (chosen)
      for (var key in chosen)
        if (typeof chosen[key] === "string")
          merged[key] = chosen[key]
    return merged
  }

  // Panel widths, because density is the thing a themed desktop is actually
  // about and a 340px list is a guess about someone else's screen. Both are
  // still clamped to what the screen allows.
  readonly property int popupWidth: Math.max(160, Number(setting("popupWidth", 340)) || 340)
  readonly property int panelWidth: Math.max(160, Number(setting("panelWidth", 380)) || 380)

  /// How strongly a row lights up under the cursor. One value, so the popup,
  /// the pickers and the grouping panel cannot drift apart from each other.
  /// Defaults to the shell's own hover strength rather than a number of this
  /// widget's choosing, so rows here light up like rows everywhere else.
  readonly property real highlight: {
    var given = Number(setting("highlight", Style.hoverFillAlpha))
    return isNaN(given) ? Style.hoverFillAlpha : Math.max(0, Math.min(1, given))
  }

  // The theme's own cursor colour at whatever strength the household asked
  // for. Derived from the bar's foreground *and* the theme accent, the way
  // every first-party row is: a fill mixed from the foreground alone ignored
  // the one colour a themed desktop uses to say "here".
  readonly property color highlightFill: bar
    ? Util.alpha(Style.hoverStateColor(bar.foreground, Color.accent), highlight)
    : "transparent"

  /// What marks the row that already is the thing - the playing track in a
  /// queue. Left at the shell's own strength: this says "this one", which is
  /// not the same claim as the cursor and does not follow it to zero.
  readonly property color selectedFill: bar
    ? Style.selectedFillFor(bar.foreground, Color.accent)
    : "transparent"

  readonly property bool showState: setting("showState", true) !== false
  readonly property bool showMembers: setting("showMembers", true) !== false

  // Cover art in the popup and the picker, off in `shell.json` for anyone whose
  // bar is themed tightly enough that album covers are an intrusion. Never on
  // the pill itself, which is always on screen - see CoverArt.qml.
  readonly property bool showArt: setting("art", true) !== false

  // Which service the picker searches, and how many hits to ask for. Only
  // services with anonymous access can be searched at all - the CLI says so
  // plainly if this names one that cannot. Set it to "" to leave the picker
  // exactly as it was, with no network call behind it.
  //
  // Two names mean "more than one", the same way `browseServices` takes "all":
  // **"all"** asks every service that can answer, at once, and **"linked"** asks
  // only those with an account. A merged reply carries each hit's own service,
  // which is what `playSearchResult` already reads, so a row plays from wherever
  // it came from.
  readonly property string searchService: String(setting("searchService", "TuneIn") || "")
  readonly property bool searchMerged: searchService === "all" || searchService === "linked"
  readonly property bool searchOnlyLinked: searchService === "linked"
  readonly property bool searchEnabled: searchService !== ""
  // Per service, not in total. Twenty is right for one service and wrong for
  // thirty-five, which is why the CLI defaults differently for each; the widget
  // has to pick a number explicitly, so it makes the same distinction.
  readonly property int searchCount: {
    var fallback = searchMerged ? 5 : 20
    return Math.max(1, Number(setting("searchCount", fallback)) || fallback)
  }
  // Which of the service's categories the search row queries, passed to the
  // CLI as `-c`. Empty means the CLI's default (the service's "all" when it
  // has one, else its first category). Worth setting for a library-shaped
  // service: "tracks" is what a song title typed into a picker means on Plex.
  readonly property string searchCategory: String(setting("searchCategory", "") || "")
  // How long typing must stop before a merged search runs itself, in
  // milliseconds. Long enough that a word typed at speed is one request, short
  // enough not to feel like waiting. 0 turns it off and leaves the search row as
  // the only way in, which is what this did before.
  readonly property int searchDelay: Math.max(0, Number(setting("searchDelay", 600)) || 0)

  // Rows shown under one category heading inside a service's results, before
  // **More ›** offers the rest. Four, because six categories at four apiece is
  // already a screenful and the point of the grouping is to be scannable.
  readonly property int searchPerCategory: Math.max(1, Number(setting("searchPerCategory", 4)) || 4)
  // Rows one category shows once **More ›** has been pressed. The drill-in
  // fetches one more than this, and that extra row is never displayed - it is
  // there to answer "is there more?", which nothing else can: the envelope's
  // `total` is summed across every category, so it cannot speak for one.
  readonly property int searchCategoryCount: Math.max(1, Number(setting("searchCategoryCount", 20)) || 20)
  // The ceiling on **Show all ›**, which re-fetches deeper. Arbitrary on
  // purpose: past a hundred rows of one category nobody is reading, they are
  // searching again.
  readonly property int searchCategoryAll: Math.max(1, Number(setting("searchCategoryAll", 100)) || 100)

  // Rows beneath one service's heading, before **More** offers the rest.
  // Three is what Sonos's own mobile app shows, and about as many as anyone
  // reads per service when twenty of them answered.
  readonly property int searchPerService: Math.max(1, Number(setting("searchPerService", 3)) || 3)

  // Which services the picker offers to walk. A service's own containers - a
  // personal library, a "For You", a genre tree - are the half of a linked
  // account no search term can name. Unset, the list is discovered: a row for
  // `searchService`, then one per account this machine has linked, because
  // `x2rock link` already named the services that matter and naming them a
  // second time here configures nothing. The 30-odd anonymous services stay
  // out of the discovered default on purpose - nobody chose them, and a picker
  // that lists a catalogue answers a different question from "what should this
  // room play". Naming `browseServices` by hand still wins verbatim, which is
  // how one of those anonymous services gets a row - and `[]` still turns
  // browsing off.
  // `"all"`: every service the household can reach rather than the discovered
  // few. Its own property because two places ask - the list below, and the
  // picker, which only pays for the read when the answer is wanted.
  readonly property var browseServicesSetting: setting("browseServices", null)
  readonly property bool browseAllServices: typeof browseServicesSetting === "string"
                                            && browseServicesSetting.toLowerCase() === "all"
  // `browseServices: []` is browsing turned off by hand - the third named mode
  // of that setting, beside "all" and a list - and the Services door goes with it.
  readonly property bool browsingOff: Array.isArray(browseServicesSetting)
                                      && browseServicesSetting.length === 0

  readonly property var browseServices: {
    if (root.browseAllServices) return root.householdServices
    var given = root.browseServicesSetting
    if (Array.isArray(given)) {
      var names = []
      for (var i = 0; i < given.length; i++)
        if (typeof given[i] === "string" && given[i] !== "") names.push(given[i])
      return names
    }
    // Seeded with the searched service, but only when that names one: under
    // "all" or "linked" it names a mode, and a browse row called "all" would
    // ask the CLI to open a service that does not exist.
    var out = (root.searchService !== "" && !root.searchMerged) ? [root.searchService] : []
    for (var j = 0; j < root.linkedServices.length; j++) {
      var linked = root.linkedServices[j]
      var seen = false
      for (var k = 0; k < out.length; k++)
        if (out[k].toLowerCase() === linked.toLowerCase()) { seen = true; break }
      if (!seen) out.push(linked)
    }
    return out
  }
  readonly property int browseCount: Math.max(1, Number(setting("browseCount", 100)) || 100)

  // The three steps down from the bar foreground, named once: a control the
  // source does not allow, one it allows but that is off, and secondary text.
  // Bindings that mix these with per-room state re-run often; the darkening
  // itself only depends on the theme, so compute it here instead. Guarded
  // because the host injects `bar` after construction - the base class takes
  // the same care with its own `vertical` and `barSize`.
  readonly property color disabledFg: bar ? Qt.darker(bar.foreground, 2.0) : "transparent"
  readonly property color offFg: bar ? Qt.darker(bar.foreground, 1.6) : "transparent"
  readonly property color secondaryFg: bar ? Qt.darker(bar.foreground, 1.35) : "transparent"

  visible: rooms.length > 0
  implicitWidth: rooms.length > 0 ? glyph.implicitWidth + Style.space(14) : 0
  implicitHeight: barSize

  // Scroll ticks accumulate and fire once, so a flick is one relative volume
  // command rather than ten processes; the player coalesces changes anyway.
  property int pendingVolumeDelta: 0

  Timer {
    id: volumeTimer
    interval: 150
    onTriggered: {
      if (root.pendingVolumeDelta === 0 || !root.focused) return
      var delta = Math.max(-100, Math.min(100, root.pendingVolumeDelta))
      var sign = delta > 0 ? "+" : ""
      root.bar.run(Util.shellQuote(root.command) + " vol " + sign + delta
                   + " -r " + Util.shellQuote(root.focused.identity))
      root.pendingVolumeDelta = 0
    }
  }

  function nudgeVolume(player, ticks) {
    // Nothing here can move a level set on an amplifier, and the CLI this ends
    // up calling refuses it in as many words - into a `bar.run` whose output
    // nobody reads. The slider is already withdrawn on such a room; the scroll
    // gesture and the popup's volume keys reach it without one.
    if (!player || root.fixedVolume(player)) return
    root.focusedName = player.identity
    root.pendingVolumeDelta += ticks * 2
    volumeTimer.restart()
  }

  // What a room's controls actually do, named once here rather than inside the
  // buttons, because the popup's key map has to reach the same decisions - and
  // a second copy of "which repeat states does this source allow" is a second
  // thing to get wrong. Each one takes the room it acts on and makes it the
  // focused one, which is what the pill and the scroll gesture follow.
  /// Whether this room's transport button should read "stop" rather than
  /// "pause" - which is the player's own answer, not a guess about the source.
  ///
  /// A live stream reports `canPause: false` and `canStop: true`, and MPRIS
  /// carries the first through as `CanPause`. Quickshell gates
  /// `canTogglePlaying` on it, so the pause button was inert on a station: it
  /// looked like a working control and did nothing, which is worse than not
  /// offering one.
  ///
  /// Only while playing. Stopped, the same button is `play` and MPRIS allows
  /// that - `CanPlay` stays true on a station, which is how it starts again.
  function stopRather(player) {
    return !!(player && player.isPlaying && !player.canPause
              && root.transportAvailable(player))
  }

  /// Whether transport applies to this room at all - false while it is on its
  /// TV input, where the source is the television and its own remote owns
  /// play, pause and skip. The player says as much: a room on TV reports
  /// `canPause`, `canSkip`, `canSkipBack`, `canSeek` and `canStop` all false,
  /// and the Sonos app offers no transport for such a room either, only volume,
  /// grouping, Night Sound, Speech Enhancement and a sleep timer.
  ///
  /// `canPause: false` alone is not enough to decide this, which is the bug it
  /// fixes: a live stream reports that too but *can* be stopped, so
  /// [`stopRather`] read the two as one and offered a stop button that called a
  /// pause the player refuses. Lit control, nothing happens. Only the TV case
  /// has no verb behind it at all, so only the TV case hides.
  /// Callers hold the slot rather than hiding it: a Row skips an invisible
  /// child, so `visible` let the picker, queue and slider slide left into the
  /// gap and reflowed the whole row the moment a room went to TV input.
  /// Opacity keeps each glyph's width in the layout and `enabled` takes its
  /// MouseArea out of the input path - `enabled` propagates to children, which
  /// is what disarms the cursor shape with it. So the space stays exactly as
  /// wide as the controls it is not offering, and nothing else moves.
  ///
  /// Also false with no source at all, for the same reason and with the same
  /// answer from the Sonos app: it shows "No Content", withdraws transport, the
  /// position bar and the modes, and leaves volume and mute. Before this the
  /// play button was lit on such a room and did nothing.
  function transportAvailable(player) {
    return !!player && !root.onTvInput(player) && !root.noSource(player)
  }

  function togglePlay(player) {
    if (!player || !root.transportAvailable(player)) return
    root.focusedName = player.identity
    // Stop is a different MPRIS verb from pause and is gated on CanControl
    // rather than CanPause, which is exactly why it works here. It maps to the
    // player's own `pause`, which does stop a stream - the refusal was never
    // the command, only the capability flag in front of it.
    if (root.stopRather(player)) player.stop()
    else if (player.canTogglePlaying) player.togglePlaying()
  }

  /// Night sound and speech enhancement, the two the Sonos app offers a room on
  /// its TV input. Present only for a soundbar - the daemon omits both keys
  /// otherwise - so an absent key means "no such setting here", not "off".
  function soundbarSetting(player, key) {
    if (!player || !player.metadata) return undefined
    var v = player.metadata["x2rock:" + key]
    return v === undefined ? undefined : v === true
  }

  /// What the button should read, with this session's own toggles laid over the
  /// daemon's value.
  ///
  /// The overlay is not impatience, it is the only thing there is: the
  /// `homeTheater:1` subscription accepts a subscribe and then never sends an
  /// event, so a write - ours or the Sonos app's - does not come back. The
  /// daemon's value is therefore right when it was read and never again, and a
  /// button with no overlay would show the opposite of what it just did.
  function soundbarState(player, key) {
    if (!player) return undefined
    var pending = root.pendingSoundbar[player.identity + ":" + key]
    if (pending !== undefined) return pending
    return root.soundbarSetting(player, key)
  }

  /// Flip one of them. The write is `x2rock eq`, because MPRIS has no verb for
  /// either and the Control API refuses the write (`ERROR_NO_PERMISSION`) - it
  /// goes out over UPnP `SetEQ`, which is what the CLI already does.
  function toggleSoundbar(player, key, flag) {
    // Guarded like every other one-shot Process here, and before the overlay
    // is written: a running Process ignores a new `command`, so a fast second
    // press would show the toggle flipped while nothing was sent - the exact
    // lie the overlay exists to prevent.
    if (!player || soundbarProc.running) return
    var now = root.soundbarState(player, key)
    if (now === undefined) return
    root.focusedName = player.identity
    var next = !now
    var overlay = {}
    for (var k in root.pendingSoundbar) overlay[k] = root.pendingSoundbar[k]
    overlay[player.identity + ":" + key] = next
    root.pendingSoundbar = overlay
    soundbarProc.command = [root.command, "-r", player.identity,
                            "eq", flag, next ? "on" : "off"]
    soundbarProc.running = true
  }

  function skip(player, forward) {
    if (!player || !(forward ? player.canGoNext : player.canGoPrevious)) return
    root.focusedName = player.identity
    if (forward) player.next()
    else player.previous()
  }

  // MPRIS has no CanLoop, so what the current source allows arrives as
  // x2rock:* metadata; a radio stream allows neither and the control dims.
  function repeatAvailable(player) {
    if (!player || !player.loopSupported) return false
    return player.metadata["x2rock:canRepeat"] === true
      || player.metadata["x2rock:canRepeatOne"] === true
  }

  // Off -> all -> one -> off, the way Sonos, MPRIS LoopStatus and the Sonos
  // app all model it, skipping whichever states this source cannot do.
  function cycleRepeat(player) {
    if (!repeatAvailable(player)) return
    root.focusedName = player.identity
    var now = player.loopState
    if (now === MprisLoopState.None)
      player.loopState = player.metadata["x2rock:canRepeat"] === true
        ? MprisLoopState.Playlist : MprisLoopState.Track
    else if (now === MprisLoopState.Playlist
        && player.metadata["x2rock:canRepeatOne"] === true)
      player.loopState = MprisLoopState.Track
    else
      player.loopState = MprisLoopState.None
  }

  function shuffleAvailable(player) {
    return !!player && player.shuffleSupported
      && player.metadata["x2rock:canShuffle"] === true
  }

  function toggleShuffle(player) {
    if (!shuffleAvailable(player)) return
    root.focusedName = player.identity
    player.shuffle = !player.shuffle
  }

  // Move the focused room by one. Clamped rather than wrapping: the list is
  // short enough that running off the end reads as a mistake, not a loop.
  function selectRoomBy(step) {
    if (root.rooms.length === 0) return
    var at = 0
    for (var i = 0; i < root.rooms.length; i++)
      if (root.rooms[i] === root.focused) at = i
    var next = Math.max(0, Math.min(root.rooms.length - 1, at + step))
    root.focusedName = root.rooms[next].identity
  }

  // The pill is the speaker glyph, lit when the focused room is playing. Which
  // room that is belongs to the popup, where it is said once per room with the
  // controls that act on it; on the bar it was a lone word that changed under
  // you as focus moved. Hovering still names it, and the track, in the tooltip.
  Text {
    textFormat: Text.PlainText
    id: glyph
    anchors.centerIn: parent
    text: root.glyphs.speaker
    color: root.focused && root.focused.isPlaying
      ? root.bar.barForeground
      : Qt.darker(root.bar.barForeground, 1.5)
    font.family: root.bar.fontFamily
    font.pixelSize: Style.font.body
  }

  MouseArea {
    id: pillArea
    anchors.fill: parent
    hoverEnabled: true
    cursorShape: Qt.PointingHandCursor
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton

    onClicked: function(mouse) {
      if (mouse.button === Qt.MiddleButton) {
        root.togglePlay(root.focused)
      } else {
        root.toggle()
      }
    }

    onWheel: function(wheel) {
      root.nudgeVolume(root.focused, wheel.angleDelta.y > 0 ? 1 : -1)
    }

    onEntered: {
      if (!root.bar || !root.focused) return
      var line = root.focused.identity
      if (root.focused.trackTitle)
        line += ": "
          + (root.isLiveStream(root.focused) ? root.glyphs.radio + " " : "")
          + root.nowLine(root.focused)
      root.bar.showTooltip(root, line)
    }
    onExited: if (root.bar) root.bar.hideTooltip(root)
  }

  // A KeyboardPanel, not a PopupCard: a PopupCard takes a focus grab for
  // click-away dismissal and never keyboard focus, and Omarchy is a desktop
  // meant to be drivable without a mouse. Nothing else about the swap is
  // interesting - KeyboardPanel's API is a subset of PopupCard's, and this
  // card used none of the parts left out.
  KeyboardPanel {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    // Qt needs a focused item inside the surface before a key handler runs.
    focusTarget: roomKeys
    contentWidth: popup.fittedContentWidth(Style.space(root.popupWidth))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Item {
      anchors.fill: parent

      // One key per control on the selected room, rather than a cursor walking
      // a row of ten: the fourth room's queue is three downs and a q. The
      // selected room is the focused one - the room whose name is bold, which
      // the pill and the scroll gesture already follow - so the keyboard moves
      // the same cursor the mouse does. Not PanelKeyCatcher: it claims h/j/k/l
      // and x, and here the letters are the controls.
      FocusScope {
        id: roomKeys
        anchors.fill: parent
        focus: true

        Keys.onPressed: function(event) {
          var player = root.focused
          if (event.key === Qt.Key_Escape) {
            root.close()
          } else if (event.key === Qt.Key_Down) {
            root.selectRoomBy(1)
          } else if (event.key === Qt.Key_Up) {
            root.selectRoomBy(-1)
          } else if (event.key === Qt.Key_Right) {
            root.nudgeVolume(player, 1)
          } else if (event.key === Qt.Key_Left) {
            root.nudgeVolume(player, -1)
          } else if (event.key === Qt.Key_Space) {
            root.togglePlay(player)
          } else if (event.key === Qt.Key_N) {
            root.skip(player, true)
          } else if (event.key === Qt.Key_P) {
            root.skip(player, false)
          } else if (event.key === Qt.Key_R) {
            root.cycleRepeat(player)
          } else if (event.key === Qt.Key_S) {
            root.toggleShuffle(player)
          } else if (event.key === Qt.Key_F) {
            if (player) root.openPicker(player.identity)
          } else if (event.key === Qt.Key_Q) {
            if (player && !root.upnpOff(player)) root.openQueue(player.identity)
          } else if (event.key === Qt.Key_G) {
            // The keys are only offered where the glyphs are: no grouping or
            // party in a one-speaker household, no TV on a speaker without one.
            if (player && root.totalRooms > 1) root.openGrouping(player.identity)
          } else if (event.key === Qt.Key_Y) {
            if (player && root.totalRooms > 1) root.toggleParty(player.identity)
          } else if (event.key === Qt.Key_T) {
            if (root.canSwitchToTv(player)) root.switchToTv(player.identity)
          } else if (event.key === Qt.Key_U) {
            root.rateTrack(player, true)
          } else if (event.key === Qt.Key_D) {
            root.rateTrack(player, false)
          } else {
            return
          }
          event.accepted = true
        }
      }

      Column {
        id: column
        width: parent.width
        spacing: Style.space(10)

        Repeater {
          model: root.rooms

          Column {
            id: roomRow
            required property var modelData
            readonly property var player: modelData
            // Read once per row rather than in each binding below. Every one of
            // these goes through `player.metadata`, and a metadata read hands
            // QML the whole map afresh - which now happens on every volume
            // tick, since the daemon announces the level with it.
            readonly property bool muted: root.isMuted(roomRow.player)
            readonly property bool fixedVolume: root.fixedVolume(roomRow.player)
            readonly property real level: root.volumeLevelOf(roomRow.player)
            // Repeat and shuffle collapse only where something takes their two
            // slots: on TV input the soundbar's night sound and speech
            // enhancement do, so reserving space there would leave two gaps.
            // With no source at all nothing replaces them, so they are held
            // blank the way the transport glyphs are - otherwise the slider on
            // that one row grows by two glyphs and no two rows line up.
            readonly property bool modesReplaced: root.onTvInput(roomRow.player)
            readonly property bool modesBlank: root.noSource(roomRow.player)

            width: column.width
            spacing: Style.space(4)

            // Art beside the room's text; the controls below keep the full width.
            Row {
              width: parent.width
              spacing: Style.space(8)

              CoverArt {
                id: roomArt
                visible: root.showArt
                width: visible ? size : 0
                size: Style.space(root.artSize)
                url: root.artFor(roomRow.player.trackArtUrl || "")
                // TV audio carries no artwork, and a speaker glyph for it says
                // the wrong thing - what is playing is the television.
                placeholder: root.onTvInput(roomRow.player)
                  ? root.glyphs.tv : root.glyphs.speaker
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
              }

              Column {
                width: parent.width
                  - (roomArt.visible ? roomArt.width + parent.spacing : 0)
                  - (switches.width > 0 ? switches.width + parent.spacing : 0)
                spacing: Style.space(2)

                MouseArea {
                  width: parent.width
                  height: header.implicitHeight
                  hoverEnabled: true
                  onWheel: function(wheel) {
                    root.nudgeVolume(roomRow.player, wheel.angleDelta.y > 0 ? 1 : -1)
                  }
                  onClicked: root.focusedName = roomRow.player.identity

                  Row {
                    id: header
                    width: parent.width
                    spacing: Style.space(8)

                    Text {
                      textFormat: Text.PlainText
                      text: roomRow.player.identity || "?"
                      color: root.bar.foreground
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.body
                      font.bold: root.focused === roomRow.player
                    }

                    Text {
                      textFormat: Text.PlainText
                      visible: root.showState
                      text: roomRow.player.isPlaying ? root.strings.playing : root.strings.paused
                      color: root.offFg
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.caption
                      anchors.verticalCenter: parent.verticalCenter
                    }
                  }
                }

                // What the TV is actually sending. The one line here worth
                // reading at a glance rather than on purpose: a source that has
                // dropped to stereo says so nowhere else.
                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  visible: text !== ""
                  text: root.inputFormatOf(roomRow.player)
                  color: root.bar.foreground
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }

                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  visible: root.showMembers && text !== ""
                  text: {
                    var members = root.membersOf(roomRow.player)
                    return members.length > 1 ? members.join(" + ") : ""
                  }
                  color: root.offFg
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }

                // A live stream is marked rather than described. The name of a
                // station reads exactly like the name of a track - "Jazz Club"
                // says nothing about whether it ends - and the difference is
                // what decides whether seeking or a queue position mean
                // anything. The glyph carries it in the width a glyph costs.
                Row {
                  width: parent.width
                  spacing: Style.space(4)
                  visible: nowText.text !== ""

                  Text {
                    textFormat: Text.PlainText
                    id: nowMark
                    visible: root.isLiveStream(roomRow.player)
                    // No width of its own: `width: visible ? implicitWidth : 0`
                    // was a binding loop on width once a stream showed the mark.
                    // Row lays out only visible children, so a hidden mark
                    // takes no room, and the title below accounts for it.
                    text: root.glyphs.radio
                    color: root.secondaryFg
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.caption
                    anchors.verticalCenter: parent.verticalCenter

                    // The station, on the one thing that is always there to
                    // point at. The line below carries it in full, but it
                    // elides on a narrow panel and hides when it would repeat
                    // the line above - and the mark does neither.
                    MouseArea {
                      anchors.fill: parent
                      anchors.margins: -Style.space(2)
                      hoverEnabled: true
                      onEntered: {
                        if (!root.bar) return
                        // Falls back to the title, which on a service with no
                        // track *is* the station. Never an empty tooltip.
                        var name = root.stationOf(roomRow.player)
                          || String(roomRow.player.trackTitle || "")
                        if (name !== "") root.bar.showTooltip(nowMark, name)
                      }
                      onExited: if (root.bar) root.bar.hideTooltip(nowMark)
                    }
                  }

                  Text {
                    textFormat: Text.PlainText
                    id: nowText
                    // Whatever the mark did not take, so a long title elides at
                    // the row's edge rather than past it. Computed from the
                    // mark's natural width rather than from this item's own
                    // `x`: inside a Row the layout assigns `x`, and a width
                    // that reads it would loop. A hidden mark takes nothing,
                    // spacing included, since a hidden Item still reports an
                    // implicit width.
                    width: parent.width
                           - (nowMark.visible ? nowMark.implicitWidth + parent.spacing : 0)
                    // Station name when there is no title at all: without the
                    // fallback the whole line hides, and the mark goes with it,
                    // so a playing stream would show nothing rather than less.
                    text: root.nowLine(roomRow.player)
                    color: root.secondaryFg
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }

                // The station, once, under whatever is actually sounding -
                // including a `play-url` stream's host, which the daemon leaves
                // in the title and `stationLabel` recovers. Hidden when it would
                // only repeat the line above, which is the case the daemon's own
                // empty station used to cover and no longer can now that the
                // headline is promoted over it.
                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  visible: text !== "" && text !== nowText.text
                  text: root.stationLabel(roomRow.player)
                  color: root.offFg
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }
              }

              // The room's three switches - TV input, party mode and grouping -
              // in a cell of their own beside the text: they change what the
              // whole room is doing, which is not what the transport row below
              // is for.
              Row {
                id: switches
                spacing: Style.space(6)
                // Top, not centre: level with the room name is what "beside the
                // text" means on a card whose text can be four lines deep.
                // Centred, these drifted down towards the transport row and read
                // as belonging to it.
                anchors.top: parent.top

                // The room's own source sits left of the pair that reach beyond
                // it: changing what this room plays is not the same errand as
                // deciding which rooms play along.
                Text {
                  textFormat: Text.PlainText
                  // With UPnP off there is no switching to it, but a room that
                  // is already on its TV input still says so.
                  visible: root.canSwitchToTv(roomRow.player)
                    || (root.hasTvInput(roomRow.player) && root.onTvInput(roomRow.player))
                  text: root.glyphs.tv
                  // Lit while it is the source, dim while it is merely available.
                  color: root.onTvInput(roomRow.player)
                    ? root.bar.foreground : root.offFg
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.body

                  MouseArea {
                    id: tvMouse
                    anchors.fill: parent
                    anchors.margins: -Style.space(4)
                    enabled: root.canSwitchToTv(roomRow.player)
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.switchToTv(roomRow.player.identity)
                  }

                  PanelToolTip {
                    visible: tvMouse.containsMouse && text !== ""
                    text: root.onTvInput(roomRow.player)
                      ? root.strings.tooltipTvOn : root.strings.tooltipTv
                    fontFamily: root.bar.fontFamily
                  }
                }

                Column {
                  spacing: Style.space(2)

                  // Nothing to party with in a one-speaker household.
                  Text {
                    textFormat: Text.PlainText
                    id: partyButton
                    visible: root.totalRooms > 1
                    text: root.glyphs.party
                    color: root.partying ? root.bar.foreground : root.offFg
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.body
                    anchors.horizontalCenter: parent.horizontalCenter

                    MouseArea {
                      id: partyMouse
                      anchors.fill: parent
                      anchors.margins: -Style.space(4)
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.toggleParty(roomRow.player.identity)
                    }

                    PanelToolTip {
                      visible: partyMouse.containsMouse && text !== ""
                      text: root.partying
                        ? root.strings.tooltipPartyOn : root.strings.tooltipParty
                      fontFamily: root.bar.fontFamily
                    }
                  }

                  // Grouping belongs beside party, not beside the volume slider:
                  // one builds a group a room at a time, the other builds the
                  // whole-house one, and they are the same decision at two sizes.
                  Text {
                    textFormat: Text.PlainText
                    // Only worth offering when there is another room to group with.
                    visible: root.totalRooms > 1
                    text: root.glyphs.group
                    color: root.bar.foreground
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.body
                    anchors.horizontalCenter: parent.horizontalCenter

                    MouseArea {
                      id: groupMouse
                      anchors.fill: parent
                      anchors.margins: -Style.space(4)
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onClicked: root.openGrouping(roomRow.player.identity)
                    }

                    PanelToolTip {
                      visible: groupMouse.containsMouse && text !== ""
                      // A grouped room says how big the group it is already in
                      // is; an ungrouped one has nothing to report.
                      text: {
                        var members = root.membersOf(roomRow.player)
                        return members.length > 1
                          ? root.strings.tooltipGroupOf.arg(members.length)
                          : root.strings.tooltipGroup
                      }
                      fontFamily: root.bar.fontFamily
                    }
                  }
                }
              }
            }

            Row {
              width: parent.width
              spacing: Style.space(10)

              Text {
                textFormat: Text.PlainText
                text: root.glyphs.previous
                // Held, not hidden - see transportAvailable.
                opacity: root.transportAvailable(roomRow.player) ? 1 : 0
                enabled: root.transportAvailable(roomRow.player)
                color: roomRow.player.canGoPrevious
                  ? root.bar.foreground : root.disabledFg
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: roomRow.player.canGoPrevious ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: root.skip(roomRow.player, false)
                }
              }

              Text {
                textFormat: Text.PlainText
                text: root.stopRather(roomRow.player)
                  ? root.glyphs.stop
                  : (roomRow.player.isPlaying ? root.glyphs.pause : root.glyphs.play)
                // Held, not hidden - see transportAvailable.
                opacity: root.transportAvailable(roomRow.player) ? 1 : 0
                enabled: root.transportAvailable(roomRow.player)
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.togglePlay(roomRow.player)
                }
              }

              Text {
                textFormat: Text.PlainText
                text: root.glyphs.next
                // Held, not hidden - see transportAvailable.
                opacity: root.transportAvailable(roomRow.player) ? 1 : 0
                enabled: root.transportAvailable(roomRow.player)
                color: roomRow.player.canGoNext
                  ? root.bar.foreground : root.disabledFg
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: roomRow.player.canGoNext ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: root.skip(roomRow.player, true)
                }
              }

              // Shown where the daemon says there is a track id to rate - see
              // root.rateable - rather than wherever the transport is: a live
              // stream or the TV input has thumbs that could only ever fail.
              Text {
                textFormat: Text.PlainText
                text: root.glyphs.thumbsUp
                opacity: root.rateable(roomRow.player) ? 1 : 0
                enabled: root.rateable(roomRow.player)
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.rateTrack(roomRow.player, true)
                }
              }

              Text {
                textFormat: Text.PlainText
                text: root.glyphs.thumbsDown
                opacity: root.rateable(roomRow.player) ? 1 : 0
                enabled: root.rateable(roomRow.player)
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.rateTrack(roomRow.player, false)
                }
              }

              // A radio stream dims this the way an unskippable one dims next:
              // see root.repeatAvailable for what the source is allowed to do.
              Text {
                textFormat: Text.PlainText
                id: repeatButton
                readonly property bool available: root.repeatAvailable(roomRow.player)

                text: roomRow.player.loopState === MprisLoopState.Track ? root.glyphs.repeatOne : root.glyphs.repeat
                // See roomRow.modesReplaced.
                visible: !roomRow.modesReplaced
                opacity: roomRow.modesBlank ? 0 : 1
                enabled: !roomRow.modesBlank
                color: !available ? root.disabledFg
                  : roomRow.player.loopState !== MprisLoopState.None
                    ? root.bar.foreground : root.offFg
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: repeatButton.available ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: root.cycleRepeat(roomRow.player)
                }
              }

              Text {
                textFormat: Text.PlainText
                id: shuffleButton
                readonly property bool available: root.shuffleAvailable(roomRow.player)

                text: root.glyphs.shuffle
                // See roomRow.modesReplaced.
                visible: !roomRow.modesReplaced
                opacity: roomRow.modesBlank ? 0 : 1
                enabled: !roomRow.modesBlank
                color: !available ? root.disabledFg
                  : roomRow.player.shuffle ? root.bar.foreground : root.offFg
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: shuffleButton.available ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: root.toggleShuffle(roomRow.player)
                }
              }

              // What the Sonos app offers a room on its TV input in place of
              // play modes it cannot use. Only for a soundbar: `soundbarState`
              // is undefined when the daemon sent no such key, and the button
              // does not appear at all rather than appearing inert.
              Repeater {
                model: [
                  { key: "nightMode", glyph: "nightSound", flag: "--night",
                    tip: root.strings.tooltipNightSound },
                  { key: "enhanceDialog", glyph: "speech", flag: "--dialog",
                    tip: root.strings.tooltipSpeech },
                ]
                Text {
                  textFormat: Text.PlainText
                  id: soundbarButton
                  required property var modelData
                  // Not `state`: QQuickItem already has one, and shadowing it
                  // is a rename away from a very confusing evening.
                  readonly property var settingOn:
                    root.soundbarState(roomRow.player, modelData.key)

                  // TV input specifically, not "no transport": a soundbar
                  // whose queue is empty has no transport either, and these
                  // two are the TV input's substitution, not an empty room's.
                  //
                  // Held blank rather than dropped where the daemon has said
                  // nothing about a setting - the seed read can fail, and a
                  // firmware can answer with one of the two - because these
                  // stand in the slots repeat and shuffle vacate, and a row
                  // short of one would grow its slider by a glyph.
                  visible: root.onTvInput(roomRow.player)
                  opacity: settingOn !== undefined ? 1 : 0
                  // Still shown with UPnP off - the daemon reads them over the
                  // Control API, so the state is true - but the write is UPnP.
                  enabled: settingOn !== undefined && !root.upnpOff(roomRow.player)
                  text: root.glyphs[modelData.glyph]
                  color: settingOn === true ? root.bar.foreground : root.offFg
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.body
                  anchors.verticalCenter: parent.verticalCenter

                  MouseArea {
                    id: soundbarMouse
                    anchors.fill: parent
                    anchors.margins: -Style.space(4)
                    hoverEnabled: true
                    cursorShape: soundbarButton.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: root.toggleSoundbar(roomRow.player,
                                                   soundbarButton.modelData.key,
                                                   soundbarButton.modelData.flag)
                  }

                  PanelToolTip {
                    visible: soundbarMouse.containsMouse && text !== ""
                    text: soundbarButton.modelData.tip
                    fontFamily: root.bar.fontFamily
                  }
                }
              }

              // Content, rather than transport: pick something for this room to
              // play. The room is whichever row the note was on, so choosing
              // never involves choosing a room as well.
              Text {
                textFormat: Text.PlainText
                text: root.glyphs.music
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.openPicker(roomRow.player.identity)
                }
              }

              Text {
                textFormat: Text.PlainText
                text: root.glyphs.queue
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                anchors.verticalCenter: parent.verticalCenter
                // The queue is read over UPnP. Held blank rather than dropped,
                // like the soundbar pair, so the slider beside it keeps its
                // width.
                opacity: root.upnpOff(roomRow.player) ? 0 : 1
                enabled: !root.upnpOff(roomRow.player)

                MouseArea {
                  anchors.fill: parent
                  anchors.margins: -Style.space(4)
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.openQueue(roomRow.player.identity)
                }
              }

              PanelSlider {
                id: volumeSlider
                bar: root.bar
                // The buttons to the left take what they need first; the slider
                // gets the rest, but never so little that it cannot be dragged.
                width: Math.max(Style.space(48),
                                parent.width - x - volumeLabel.width - Style.space(20))
                anchors.verticalCenter: parent.verticalCenter
                minimum: 0
                maximum: 1
                step: 0.01
                // The level regardless of mute, so a muted room's handle stays
                // where the room will come back rather than dropping to zero.
                value: roomRow.level
                // Dimmed while muted and withdrawn on a fixed volume - held,
                // not hidden, the way the transport glyphs are, so nothing in
                // the row moves. Dragging a dimmed one is still allowed and
                // unmutes, which is what the Sonos app's slider does.
                opacity: root.volumeDim(roomRow.fixedVolume, roomRow.muted)
                enabled: !roomRow.fixedVolume
                // A slider has a known position, so absolute volume is the right
                // semantic (Sonos's own guidance); set only on release so a drag
                // is one command, not a stream of them.
                onReleased: function(v) {
                  root.focusedName = roomRow.player.identity
                  roomRow.player.volume = v
                }
              }

              Text {
                textFormat: Text.PlainText
                id: volumeLabel
                // See root.volumeLabelWidth.
                width: root.volumeLabelWidth
                horizontalAlignment: Text.AlignRight
                text: root.volumeCaption(roomRow.fixedVolume, roomRow.muted,
                  volumeSlider.dragging ? volumeSlider.liveValue : roomRow.level)
                color: root.secondaryFg
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                anchors.verticalCenter: parent.verticalCenter
              }
            }
          }
        }
      }
    }
  }

  // Its own surface with its own owner, not part of the rooms popup: both
  // dismiss by calling owner.close(), so one owner would have each closing the
  // other. Only ever one of them is open - openPicker closes the popup first.
  KeyboardPanel {
    id: pickerPanel
    anchorItem: root
    bar: root.bar
    owner: pickerOwner
    open: root.pickingFor !== ""
    // Qt needs a focused item inside the surface before any key handler runs.
    focusTarget: filterField
    contentWidth: pickerPanel.fittedContentWidth(Style.space(root.panelWidth))
    contentHeight: pickerPanel.fittedContentHeight(Style.space(440))

    Item {
      anchors.fill: parent

      Text {
        textFormat: Text.PlainText
        id: pickerTitle
        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: pickerCount.left
        anchors.rightMargin: Style.space(6)
        elide: Text.ElideMiddle
        // The room is whose picker this is and never leaves; the container is
        // where in a service one currently stands. Eliding in the middle keeps
        // both ends readable, which is what matters when the two are "Media
        // Room" and a long station name.
        text: root.browsing ? root.pickingFor + "  ·  " + root.browseFrame.title
                            : root.serviceResultsFor !== ""
                              ? root.pickingFor + "  ·  " + root.serviceResultsFor
                              : root.pickingFor
        color: root.bar.foreground
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.body
        font.bold: true
      }

      Text {
        textFormat: Text.PlainText
        id: pickerCount
        anchors.verticalCenter: pickerTitle.verticalCenter
        anchors.right: parent.right
        visible: root.favoritesLoaded || root.bookmarksLoaded
                 || root.searchStatus !== "" || root.browsing
                 || root.serviceResultsFor !== ""
        // The status goes here rather than over the list: a search that is
        // running, or that failed, must not take away the rows already shown.
        // The favorites status joins it whenever the list is up, so a failed
        // favorites load is still reported instead of being swallowed by the
        // rows that survived it.
        text: {
          // Inside one service's results the count is about that service, for
          // the same reason a container's is about the container.
          if (root.serviceResultsFor !== "") {
            if (root.serviceResultsStatus !== "") return root.serviceResultsStatus
            return String(root.serviceResults.length)
          }
          // Inside a container, everything on screen belongs to that container,
          // so the count is about it and nothing else.
          if (root.browsing) {
            if (root.browseStatus !== "") return root.browseStatus
            // The index answers itself rather than fetching, so it has no browse
            // items to count - it was reading 0 of 0 with rows on screen.
            if (root.browsingIndex) {
              var shown = root.shownServices.length + root.shownLinkable.length
              var all = root.browseServices.length + root.linkableServices.length
              return shown + (root.filterText !== ""
                              ? " " + root.strings.of + " " + all : "")
            }
            var here = root.shownBrowseItems.length
            return here + (root.filterText !== ""
                           ? " " + root.strings.of + " " + root.browseItems.length : "")
          }
          if (root.searchStatus !== "") return root.searchStatus
          if (root.favoritesStatus !== "" && root.pickerRows.length > 0)
            return root.favoritesStatus
          var shown = root.shownFavorites.length + root.shownBookmarks.length
          var total = root.favorites.length + root.bookmarks.length
          return shown + (root.filterText !== "" ? " " + root.strings.of + " " + total : "")
        }
        color: root.secondaryFg
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
      }

      // A filter with no text control behind it. Every editable Qt text item
      // (TextInput, TextEdit and the TextField built on them) follows the
      // clipboard and fetches a foreign clipboard's text on each change, with
      // no size or time limit, so the query is built from key events alone.
      // The cost: no paste, no selection, no cursor inside the text and no
      // input method. A query is typed and erased from its end.
      Item {
        id: filterField
        property string text: ""
        readonly property var borderSpec: Border.controlSpec(activeFocus ? "focus" : "normal",
                                                              root.bar.foreground, Color.accent)
        anchors.top: pickerTitle.bottom
        anchors.topMargin: Style.space(8)
        anchors.left: parent.left
        anchors.right: parent.right
        height: filterLabel.implicitHeight + 2 * Style.spacing.inputPaddingY
                + Border.top(borderSpec) + Border.bottom(borderSpec)

        BorderSurface {
          anchors.fill: parent
          color: Style.controlFill(filterField.activeFocus, false, root.bar.foreground, Color.accent)
          borderSpec: filterField.borderSpec
          radius: Style.cornerRadius
        }

        Text {
          textFormat: Text.PlainText
          id: filterLabel
          anchors.verticalCenter: parent.verticalCenter
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: Style.spacing.controlPaddingX + Border.left(filterField.borderSpec)
          anchors.rightMargin: Style.spacing.controlPaddingX + Border.right(filterField.borderSpec)
          // A long query keeps its end in view, where the typing is.
          elide: filterField.text !== "" ? Text.ElideLeft : Text.ElideRight
          text: filterField.text !== "" ? filterField.text : root.strings.filterHint
          color: filterField.text !== "" ? root.bar.foreground : Qt.darker(root.bar.foreground, 1.6)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.body
        }

        // Where the next character lands; always the end.
        Rectangle {
          visible: filterField.activeFocus
          width: 1
          height: filterLabel.font.pixelSize
          anchors.verticalCenter: parent.verticalCenter
          x: filterLabel.x + (filterField.text !== "" ? Math.min(filterLabel.contentWidth, filterLabel.width) : 0)
          color: root.bar.foreground
        }

        MouseArea {
          anchors.fill: parent
          onClicked: filterField.forceActiveFocus()
        }

        onTextChanged: {
          // The old position means nothing once the list is a different list,
          // and this goes first so `onPickerRowsChanged` can settle it.
          root.selectedIndex = 0
          root.filterText = text
          root.armSearch()
          // A stale "could not reach" under a query nobody has run yet reads as
          // if the new text had already failed.
          if (root.searchStatus !== "" && !searchProc.running) root.searchStatus = ""
        }

        // Arrows and Enter drive the list; everything printable is the query.
        // PanelKeyCatcher is deliberately not used: it claims h/j/k/l/x and
        // space as navigation, which a typed name cannot survive.
        Keys.onPressed: function(event) {
          var items = root.pickerRows
          var chord = event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)
          if (event.key === Qt.Key_Escape) {
            root.closePicker()
          } else if (event.key === Qt.Key_Left && root.serviceResultsFor !== "") {
            // No `text === ""` guard, unlike the browse arm below: the drill-in
            // deliberately leaves the search term in the box and never filters
            // by it, so the box is never empty and that guard made this branch
            // unreachable. Left alone, not Backspace, because Backspace still
            // means "edit the term" and this surface has nothing else to edit.
            root.closeServiceResults()
          } else if ((event.key === Qt.Key_Backspace || event.key === Qt.Key_Left)
                     && root.browsing && filterField.text === "") {
            // Only on an empty field: a filter someone is still editing
            // outranks navigation.
            root.browseUp()
          } else if (event.key === Qt.Key_Backspace) {
            // By code point, so an emoji or other astral character goes whole.
            filterField.text = Array.from(filterField.text).slice(0, -1).join("")
          } else if (event.key === Qt.Key_Right) {
            // The way into an album or a playlist, which Enter plays.
            if (!root.openRow(items[root.selectedIndex])) return
          } else if (event.key === Qt.Key_Down) {
            root.selectedIndex = root.stepSelection(1)
          } else if (event.key === Qt.Key_Up) {
            root.selectedIndex = root.stepSelection(-1)
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            if (items.length > 0)
              root.activateRow(items[root.selectedIndex])
          } else if (!chord && event.text !== "" && !/[\x00-\x1f\x7f]/.test(event.text)) {
            filterField.text += event.text
          } else {
            return
          }
          event.accepted = true
        }
      }

      Text {
        textFormat: Text.PlainText
        id: pickerStatus
        // Only when there is genuinely nothing to show. A status must not
        // pre-empt the list: on a household with no favorites at all,
        // favoritesStatus is permanently set, and keying off it hid the search
        // row along with the empty list it was describing. Whatever the status
        // has to say is still said, in the count line, where it costs no rows.
        // Never while browsing: the back row means pickerRows is never empty
        // there, and a container's own emptiness is said in a note row instead.
        visible: !root.browsing && root.pickerRows.length === 0
                 && (root.favoritesLoaded || root.bookmarksLoaded
                     || root.favoritesStatus !== "")
        text: root.favoritesStatus !== "" ? root.favoritesStatus : root.strings.noMatch
        color: root.secondaryFg
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
        anchors.top: filterField.bottom
        anchors.topMargin: Style.space(10)
        anchors.left: parent.left
      }

      ListView {
        id: pickerList
        anchors.top: filterField.bottom
        anchors.topMargin: Style.space(8)
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        visible: !pickerStatus.visible
        clip: true
        model: root.pickerRows
        boundsBehavior: Flickable.StopAtBounds
        currentIndex: root.selectedIndex
        // Keep the keyboard selection in view when it walks off the edge.
        onCurrentIndexChanged: positionViewAtIndex(currentIndex, ListView.Contain)

        delegate: MouseArea {
          id: entry
          required property var modelData
          required property int index

          /// The row's payload, shaped the same whether it came from favorites
          /// or from a service - which is why the CLI emits both with the same
          /// field names.
          readonly property var payload: entry.modelData.item
          readonly property string kind: entry.modelData.kind
          /// A note is a sentence, not a thing to play.
          readonly property bool actionable: root.rowActionable(entry.modelData)

          width: ListView.view.width
          height: Math.max(entryText.implicitHeight, root.showArt ? entryArt.size : 0)
                  + Style.space(10)
          hoverEnabled: true
          cursorShape: entry.actionable ? Qt.PointingHandCursor : Qt.ArrowCursor
          onClicked: root.activateRow(entry.modelData)
          // Hovering moves the keyboard selection too, so the two never
          // disagree about which row Enter would play.
          onEntered: root.selectedIndex = entry.index

          // CursorSurface rather than a Rectangle of our own: the shell's
          // row chrome, whose contract is that a row paints from the panel's
          // cursor rather than from its own hover state - which is what keeps
          // one highlight on screen no matter which device moved it.
          CursorSurface {
            anchors.fill: parent
            anchors.rightMargin: Style.space(2)
            hasCursor: entry.index === root.selectedIndex
            foreground: root.bar.foreground
            fill: root.highlightFill
            currentFill: root.selectedFill
          }

          // Only rows the list actually builds ask for their cover, so
          // scrolling fetches as it goes rather than all of them at once.
          CoverArt {
            id: entryArt
            anchors.verticalCenter: parent.verticalCenter
            anchors.left: parent.left
            anchors.leftMargin: Style.space(6)
            size: Style.space(root.pickerArtSize)
            // The action rows and the empty-result note carry no art, and a
            // placeholder speaker beside them would read as a thing to play.
            // A container often does have art - services give their own sections
            // icons - so it keeps its tile; scaffolding never does.
            visible: root.showArt && !root.structuralRow(entry.kind)
            url: root.artFor(entry.payload.art_url || "")
            placeholder: root.glyphs.speaker
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
          }

          // Somewhere to go, said once at the end of the row. On an album or a
          // playlist the row plays, so the chevron is a button of its own; on
          // every other row it only says what pressing the row does.
          Text {
            textFormat: Text.PlainText
            id: entryInto
            anchors.verticalCenter: parent.verticalCenter
            anchors.right: parent.right
            anchors.rightMargin: Style.space(8)
            visible: entry.kind === "container" || entry.kind === "browseService"
                     || entry.kind === "servicesIndex" || entry.kind === "recentIndex"
                     || entry.kind === "serviceHeader"
                     || entry.kind === "linkService"
                     || (entry.kind === "categoryHeader" && entry.payload.more !== "")
            text: "›"
            color: intoArea.containsMouse ? root.bar.foreground : root.secondaryFg
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.body

            MouseArea {
              id: intoArea
              anchors.fill: parent
              anchors.margins: -Style.space(5)
              enabled: entry.kind === "container" && root.playsWhole(entry.payload)
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: if (root.bar) root.bar.showTooltip(entryInto, root.strings.openContainer)
              onExited: if (root.bar) root.bar.hideTooltip(entryInto)
              // The row underneath would play it.
              onClicked: function(mouse) {
                mouse.accepted = true
                if (root.bar) root.bar.hideTooltip(entryInto)
                root.openRow(entry.modelData)
              }
            }
          }

          // What the chevron beside it will do. On a service heading that is
          // opening the service; on a category heading it is revealing the rest
          // of that category, which only says so while there is a rest.
          Text {
            textFormat: Text.PlainText
            anchors.verticalCenter: parent.verticalCenter
            anchors.right: entryInto.left
            anchors.rightMargin: Style.space(3)
            visible: entry.kind === "serviceHeader" || entry.kind === "linkService"
                     || (entry.kind === "categoryHeader" && entry.payload.more !== "")
            // A category heading says which step pressing it takes; a service
            // heading only ever does the one thing.
            text: entry.kind === "categoryHeader" ? entry.payload.more
                  : entry.kind === "linkService" ? root.strings.link
                  : root.strings.more
            color: root.secondaryFg
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
          }

          // Add to the queue rather than play now, on the right where the row
          // already puts what it *does* - the chevron says "go here", this says
          // "keep this for later". An album or a playlist has both, side by side.
          //
          // Whether it appears is the CLI's answer, not a guess from the type:
          // see `canQueue`. A row that cannot be queued simply has no button,
          // rather than one that reports a failure after the fact.
          Text {
            textFormat: Text.PlainText
            id: entryAdd
            anchors.verticalCenter: parent.verticalCenter
            anchors.right: entryInto.visible ? entryInto.left : parent.right
            // Wide enough beside the chevron that the two press areas, each
            // reaching past its glyph, do not overlap.
            anchors.rightMargin: entryInto.visible ? Style.space(12) : Style.space(8)
            visible: entry.actionable && root.canQueue(entry.payload)
            text: root.glyphs.add
            color: addArea.containsMouse ? root.bar.foreground : root.secondaryFg
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.body

            MouseArea {
              id: addArea
              anchors.fill: parent
              // Room to hit without widening the column the text lives in.
              anchors.margins: -Style.space(5)
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: if (root.bar) root.bar.showTooltip(entryAdd, root.strings.addToQueue)
              onExited: if (root.bar) root.bar.hideTooltip(entryAdd)
              // The row underneath would play it. Adding is a different verb,
              // so the press must not reach it.
              onClicked: function(mouse) {
                mouse.accepted = true
                root.queueSearchResult(root.pickingFor, entry.payload)
              }
            }
          }

          // The same mark the room row gives what is playing, for a row that
          // is not playing yet. A station and an album are the same shape in
          // this list - a cover, a name, a service - and which one a row is
          // decides whether it ends, whether it can be seeked, and what
          // "play" even means. Left of the name, after the cover, so the
          // names still start on one line down the list.
          Text {
            textFormat: Text.PlainText
            id: entryMark
            anchors.verticalCenter: parent.verticalCenter
            anchors.left: entryArt.visible ? entryArt.right : parent.left
            anchors.leftMargin: Style.space(6)
            // A note is a sentence, not a thing to play, so it is never a
            // station however its text reads.
            visible: entry.actionable && text !== ""
            text: root.markFor(entry.payload)
            color: root.secondaryFg
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.body
          }

          Column {
            id: entryText
            anchors.verticalCenter: parent.verticalCenter
            anchors.left: entryMark.visible
              ? entryMark.right
              : (entryArt.visible ? entryArt.right : parent.left)
            anchors.right: entryAdd.visible
              ? entryAdd.left
              : (entryInto.visible ? entryInto.left : parent.right)
            anchors.leftMargin: Style.space(6)
            anchors.rightMargin: Style.space(8)
            spacing: Style.space(1)

            Text {
              textFormat: Text.PlainText
              width: parent.width
              text: entry.payload.name || ""
              // A note is not an offer, so it does not get the foreground the
              // playable rows have.
              color: entry.actionable ? root.bar.foreground : root.secondaryFg
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
              elide: Text.ElideRight
            }

            Text {
              textFormat: Text.PlainText
              width: parent.width
              visible: text !== ""
              // Inside a container the service is already in the title, so the
              // second line is the kind alone rather than "stream · iHeartRadio"
              // on every one of fifty rows.
              // Structural rows say everything on their one line. A service
              // heading carries its service so that pressing it knows where to
              // go, and the subtitle would otherwise print that name a second
              // time directly beneath itself.
              text: !entry.actionable || root.structuralRow(entry.kind) ? ""
                    : root.browsing && !root.browsingRecent ? root.browseSubtitle(entry.payload)
                    : root.favoriteSubtitle(entry.payload)
              color: root.secondaryFg
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
            }
          }
        }
      }
    }
  }

  // A surface of its own, like the favorites picker and for the same reason: a
  // bar popup takes no keyboard focus, and a queue wants arrows and Escape.
  KeyboardPanel {
    id: queuePanel
    anchorItem: root
    bar: root.bar
    owner: queueOwner
    open: root.queueFor !== ""
    focusTarget: queueKeys
    contentWidth: queuePanel.fittedContentWidth(Style.space(root.panelWidth))
    contentHeight: queuePanel.fittedContentHeight(Style.space(440))

    Item {
      anchors.fill: parent

      Text {
        textFormat: Text.PlainText
        id: queueTitle
        anchors.top: parent.top
        anchors.left: parent.left
        text: root.queueFor
        color: root.bar.foreground
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.body
        font.bold: true
      }

      Text {
        textFormat: Text.PlainText
        anchors.verticalCenter: queueTitle.verticalCenter
        anchors.right: parent.right
        visible: root.queueTotal > 0
        text: root.queueTotal + (root.queueTotal > root.queueItems.length
          ? " (first " + root.queueItems.length + ")" : "")
        color: root.secondaryFg
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
      }

      Text {
        textFormat: Text.PlainText
        id: queueStatusText
        visible: root.queueStatus !== ""
        text: root.queueStatus
        color: root.secondaryFg
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
        anchors.top: queueTitle.bottom
        anchors.topMargin: Style.space(10)
        anchors.left: parent.left
      }

      // A cursor rather than a scroll: the rows are what you came for, and
      // Enter on one is the jump that clicking it makes. Not PanelKeyCatcher:
      // it claims h/j/k/l, which would be fine here, but its space and x are
      // not - x deletes.
      FocusScope {
        id: queueKeys
        anchors.fill: parent
        focus: true

        function step(by) {
          if (root.queueItems.length === 0) return
          root.queueIndex = Math.max(0, Math.min(root.queueItems.length - 1,
                                                 root.queueIndex + by))
          queueList.positionViewAtIndex(root.queueIndex, ListView.Contain)
        }

        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape) {
            root.closeQueue()
          } else if (event.key === Qt.Key_Down) {
            queueKeys.step(1)
          } else if (event.key === Qt.Key_Up) {
            queueKeys.step(-1)
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
            var item = root.queueItems[root.queueIndex]
            if (item) root.playTrack(item.index)
          } else {
            return
          }
          event.accepted = true
        }
      }

      ListView {
        id: queueList
        anchors.top: queueStatusText.visible ? queueStatusText.bottom : queueTitle.bottom
        anchors.topMargin: Style.space(8)
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        clip: true
        model: root.queueItems
        boundsBehavior: Flickable.StopAtBounds

        delegate: MouseArea {
          id: track
          required property var modelData
          required property int index
          readonly property bool current: modelData.current === true
          width: ListView.view.width
          height: Math.max(trackText.implicitHeight, root.showArt ? trackArt.size : 0)
                  + Style.space(10)
          hoverEnabled: true
          cursorShape: Qt.PointingHandCursor
          // The row itself jumps; the glyphs at the end do their own thing.
          onClicked: root.playTrack(track.modelData.index)
          onEntered: root.queueIndex = track.index

          CursorSurface {
            anchors.fill: parent
            anchors.rightMargin: Style.space(2)
            hasCursor: track.index === root.queueIndex
            // The playing track is the one the list is already about, which
            // is what `current` is for - it used to have nothing but bold.
            current: track.current
            foreground: root.bar.foreground
            fill: root.highlightFill
            currentFill: root.selectedFill
          }

          CoverArt {
            id: trackArt
            visible: root.showArt
            anchors.verticalCenter: parent.verticalCenter
            anchors.left: parent.left
            anchors.leftMargin: Style.space(6)
            size: Style.space(root.pickerArtSize)
            url: root.artFor(track.modelData.art_url || "")
            placeholder: root.glyphs.speaker
            foreground: root.bar.foreground
            fontFamily: root.bar.fontFamily
          }

          Column {
            id: trackText
            anchors.verticalCenter: parent.verticalCenter
            anchors.left: trackArt.visible ? trackArt.right : parent.left
            anchors.right: trackButtons.left
            anchors.leftMargin: Style.space(6)
            anchors.rightMargin: Style.space(6)
            spacing: Style.space(1)

            Text {
              textFormat: Text.PlainText
              width: parent.width
              // Named rather than blank. The Sonos app's "..." -> Play Now adds
              // a queue entry with no metadata at all - verified 2026-09-01,
              // and tapping the track on its now-playing view does not do it -
              // so an empty row is a real state the player is in, not a read
              // that failed. A blank line would read as corruption.
              text: String(track.modelData.title || "") !== ""
                ? track.modelData.title
                : root.strings.untitledTrack
              // The playing track is the one thing here worth weight.
              color: track.current ? root.bar.foreground : root.secondaryFg
              font.bold: track.current
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
              elide: Text.ElideRight
            }

            Text {
              textFormat: Text.PlainText
              width: parent.width
              visible: text !== ""
              text: track.modelData.artist || ""
              color: root.offFg
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
            }
          }

          Row {
            id: trackButtons
            anchors.verticalCenter: parent.verticalCenter
            anchors.right: parent.right
            anchors.rightMargin: Style.space(8)
            spacing: Style.space(8)
            // Only on the row under the cursor: eighty rows of buttons would
            // be noise, and these are destructive enough to want deliberate.
            visible: track.containsMouse

            Text {
              textFormat: Text.PlainText
              text: root.glyphs.moveUp
              color: track.index > 0 ? root.bar.foreground : root.disabledFg
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
              MouseArea {
                anchors.fill: parent
                anchors.margins: -Style.space(3)
                cursorShape: track.index > 0 ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: if (track.index > 0)
                  root.queueEdit(["move", String(track.modelData.index),
                                  String(track.modelData.index - 1)])
              }
            }

            Text {
              textFormat: Text.PlainText
              text: root.glyphs.moveDown
              color: track.index < root.queueItems.length - 1
                ? root.bar.foreground : root.disabledFg
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
              MouseArea {
                anchors.fill: parent
                anchors.margins: -Style.space(3)
                cursorShape: track.index < root.queueItems.length - 1
                  ? Qt.PointingHandCursor : Qt.ArrowCursor
                onClicked: if (track.index < root.queueItems.length - 1)
                  root.queueEdit(["move", String(track.modelData.index),
                                  String(track.modelData.index + 1)])
              }
            }

            Text {
              textFormat: Text.PlainText
              text: root.glyphs.remove
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
              MouseArea {
                anchors.fill: parent
                anchors.margins: -Style.space(3)
                cursorShape: Qt.PointingHandCursor
                onClicked: root.queueEdit(["remove", String(track.modelData.index)])
              }
            }
          }
        }
      }
    }
  }

  // Grouping, one room at a time. Its own surface like the other two pickers,
  // and for the same reason - Escape should close it.
  KeyboardPanel {
    id: groupingPanel
    anchorItem: root
    bar: root.bar
    owner: groupingOwner
    open: root.groupingFor !== ""
    focusTarget: groupingKeys
    contentWidth: groupingPanel.fittedContentWidth(Style.space(root.panelWidth))
    contentHeight: groupingPanel.fittedContentHeight(groupingColumn.implicitHeight)

    FocusScope {
      id: groupingKeys
      anchors.fill: parent
      focus: true
      // The same shape as the popup's map: a cursor over the rows, Enter for
      // whatever clicking that row does, and left/right for the level of the
      // room it is on.
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape) {
          root.closeGrouping()
        } else if (event.key === Qt.Key_Down) {
          root.moveGroupingIndex(1)
        } else if (event.key === Qt.Key_Up) {
          root.moveGroupingIndex(-1)
        } else if (event.key === Qt.Key_Right) {
          root.nudgeGroupingVolume(0.02)
        } else if (event.key === Qt.Key_Left) {
          root.nudgeGroupingVolume(-0.02)
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          root.activateGroupingRow()
        } else if (event.key === Qt.Key_N) {
          root.normalizeGroup()
        } else {
          return
        }
        event.accepted = true
      }

      Column {
        id: groupingColumn
        width: parent.width
        spacing: Style.space(8)

        Text {
          textFormat: Text.PlainText
          text: root.groupingFor
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.body
          font.bold: true
        }

        // Only when there is a group to speak of; a room on its own has
        // nothing to leave.
        Item {
          visible: root.groupingMembers.length > 1
          width: groupingColumn.width
          height: togetherHeading.implicitHeight

          Text {
            textFormat: Text.PlainText
            id: togetherHeading
            anchors.left: parent.left
            text: root.strings.playingTogether
            color: root.offFg
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
          }

          // Opposite the heading and over the members' leave glyphs, and only
          // while their levels differ. Named under the pointer, as leave is,
          // because circular arrows alone read as "refresh".
          Text {
            textFormat: Text.PlainText
            visible: root.groupingUneven
            anchors.verticalCenter: togetherHeading.verticalCenter
            anchors.right: parent.right
            anchors.rightMargin: Style.space(8)
            text: normalizeArea.containsMouse
              ? root.strings.normalize + "  " + root.glyphs.normalize
              : root.glyphs.normalize
            color: normalizeArea.containsMouse ? root.bar.foreground : root.offFg
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption

            MouseArea {
              id: normalizeArea
              anchors.fill: parent
              anchors.margins: -Style.space(4)
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.normalizeGroup()
            }
          }
        }

        Repeater {
          model: root.groupingShownMembers

          // Not a MouseArea: the row holds a slider, and a row-wide click
          // target would have the drag that adjusts a room's volume also
          // remove it from the group.
          Item {
            id: memberRow
            required property var modelData
            required property int index
            readonly property real level: root.groupingLevelOf(memberRow.modelData)
            readonly property bool muted: root.memberIsMuted(memberRow.modelData)
            readonly property bool fixedVolume: root.memberIsFixed(memberRow.modelData)
            readonly property bool selected: root.groupingIndex === memberRow.index
            // Hovering moves the cursor rather than lighting a second one.
            readonly property bool hovered: volumeHover.hovered || leaveArea.containsMouse
            onHoveredChanged: if (hovered) root.groupingIndex = memberRow.index
            width: groupingColumn.width
            height: memberName.implicitHeight + memberVolume.height + Style.space(12)

            // The outline this row used to draw while the leave target was
            // hovered is gone: CursorSurface paints the cursor's own border,
            // and a second one underneath it said less than the word "leave"
            // appearing at the end of the row already does.
            CursorSurface {
              anchors.fill: parent
              hasCursor: memberRow.selected
              foreground: root.bar.foreground
              fill: root.highlightFill
              currentFill: root.selectedFill
            }

            Text {
              textFormat: Text.PlainText
              id: memberName
              anchors.top: parent.top
              anchors.topMargin: Style.space(4)
              anchors.left: parent.left
              anchors.leftMargin: Style.space(6)
              text: memberRow.modelData
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
            }

            Text {
              textFormat: Text.PlainText
              // The coordinator is the group; the others leave it.
              visible: memberRow.modelData !== root.groupingCoordinator
              anchors.verticalCenter: memberName.verticalCenter
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              // Named wherever the cursor is, because an unlabelled glyph
              // beside a room already in the group could read as "remove the
              // room" - and Enter needs to say what it is about to do.
              text: leaveArea.containsMouse || memberRow.selected
                ? root.strings.leave + "  " + root.glyphs.ungroup
                : root.glyphs.ungroup
              color: leaveArea.containsMouse ? root.bar.foreground : root.offFg
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption

              MouseArea {
                id: leaveArea
                anchors.fill: parent
                anchors.margins: -Style.space(4)
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.partRoom(memberRow.modelData)
              }
            }

            // This room's own level. The popup's slider stays the group's, so
            // the two are not the same control wearing different hats.
            PanelSlider {
              id: memberVolume
              bar: root.bar
              anchors.top: memberName.bottom
              anchors.topMargin: Style.space(4)
              anchors.left: parent.left
              anchors.leftMargin: Style.space(6)
              width: parent.width - Style.space(46)
              minimum: 0
              maximum: 1
              step: 0.01
              value: memberRow.level
              // Dimmed while that speaker is muted, as the room row's is, and
              // still draggable: the set unmutes it. Withdrawn entirely on a
              // fixed volume, which no set can move.
              opacity: root.volumeDim(memberRow.fixedVolume, memberRow.muted)
              enabled: !memberRow.fixedVolume
              onReleased: function(v) { root.setRoomVolume(memberRow.modelData, v) }

              // A handler rather than PanelSlider's own `_hot`: that is
              // internal, and this does not take events away from the drag.
              HoverHandler { id: volumeHover }
            }

            Text {
              textFormat: Text.PlainText
              anchors.verticalCenter: memberVolume.verticalCenter
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              text: root.volumeCaption(memberRow.fixedVolume, memberRow.muted,
                memberVolume.dragging ? memberVolume.liveValue : memberRow.level)
              color: root.secondaryFg
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
            }
          }
        }

        Text {
          textFormat: Text.PlainText
          visible: root.groupingOthers.length > 0
          text: root.groupingMembers.length > 1 ? root.strings.addAnother : root.strings.playTogetherWith
          color: root.offFg
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
        }

        Repeater {
          model: root.groupingOthers

          MouseArea {
            id: otherRow
            required property var modelData
            required property int index
            readonly property bool selected:
              root.groupingIndex === root.groupingShownMembers.length + otherRow.index
            width: groupingColumn.width
            height: otherName.implicitHeight + Style.space(8)
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: root.joinRoom(otherRow.modelData)
            onEntered: root.groupingIndex = root.groupingShownMembers.length + otherRow.index

            CursorSurface {
              anchors.fill: parent
              hasCursor: otherRow.selected
              foreground: root.bar.foreground
              fill: root.highlightFill
              currentFill: root.selectedFill
            }

            Text {
              textFormat: Text.PlainText
              id: otherName
              anchors.verticalCenter: parent.verticalCenter
              anchors.left: parent.left
              anchors.leftMargin: Style.space(6)
              text: otherRow.modelData
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.body
            }

            Text {
              textFormat: Text.PlainText
              anchors.verticalCenter: parent.verticalCenter
              anchors.right: parent.right
              anchors.rightMargin: Style.space(8)
              visible: otherRow.selected
              text: root.strings.join + "  " + root.glyphs.group
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
            }
          }
        }

        Text {
          textFormat: Text.PlainText
          visible: root.groupingOthers.length === 0 && root.groupingMembers.length > 1
          text: root.strings.everyRoomGrouped
          color: root.secondaryFg
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
    }
  }
}
