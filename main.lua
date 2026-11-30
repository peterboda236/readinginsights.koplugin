--[[
Reading Insights (plugin entry point)

This plugin adds two views, each implemented in its own file:

  insights_view.lua
    "Reading insights" - full-screen, scrollable reading-history popup
    (last week, streaks, yearly/monthly charts, all-time totals). Available
    everywhere (book view and file manager), via the Tools menu and via a
    general gesture/dispatcher action.

  book_stats_view.lua
    "Reading statistics: overview" - compact live overlay for the book
    currently open (chapter/book time left, progress, pace). Book-view only:
    it needs an open document, so it's only offered in the Tools menu while
    reading, and its gesture/dispatcher action only shows up for assignment
    under Reader gestures (not File manager gestures).

  book_info_view.lua
    "Book info" - small centered popup with the open book's cover (framed,
    rounded, with a shadow), title, author(s) and series. Book-view only,
    like the overlay above; also opened by tapping the "This book" header
    of that overlay.

This file itself only does the wiring: it loads the shared translation
module (locale.lua) and both view modules, registers the two dispatcher
actions (for gesture/shortcut assignment), builds the Tools menu entries,
and forwards the two "show popup" events to the right view.

Both view files are loaded with loadfile()(...) rather than require(...)
so they don't depend on this plugin's directory being on package.path -
they get their dependencies passed in as one named table (see below).

The insights view's settings (lib/insights_settings.lua) and data cache
(lib/insights_cache.lua) are loaded here rather than from inside the view,
for two reasons: the Tools-menu entries built below and the view itself
then read and write one shared copy, and the view's own top-level local
count stays clear of Lua's 200-per-scope limit (see those files' headers).
]]--

local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Device = require("device")
local logger = require("logger")
local Screen = Device.screen

-- Shared plugin bootstrap. A tiny inline loadfile is only needed to reach
-- pluginutil.lua; every other plugin file (including the view modules loaded
-- much further down) goes through PluginUtil.load. The small dependency-free
-- shared modules are loaded here so even this file's own setting helpers can
-- use them. See pluginutil.lua, settings.lua, statsdb.lua, popuputil.lua and
-- bookprogress.lua.
local PluginUtil
do
    local src = debug.getinfo(1, "S").source
    local dir = src:match("^@(.*/)") or "./"
    local chunk, err = loadfile(dir .. "pluginutil.lua")
    if not chunk then
        error(("Reading Insights: failed to load pluginutil.lua: %s"):format(tostring(err)))
    end
    PluginUtil = chunk()
end
local loadModule = PluginUtil.load
-- Where the plugin's files live (and the move of the old flat layout into
-- it). Loaded before everything else: it registers itself as
-- require("readinginsights_paths"), which the modules that keep files use.
loadModule("lib/paths.lua")
-- Loaded now, not when needed: "Also delete plugin settings" runs after the
-- plugin folder is gone (see ReadingInsights:deletePluginSettings).
local Cleanup      = loadModule("lib/cleanup.lua")
local Prefs        = loadModule("lib/prefs.lua")
local StatsDb      = loadModule("lib/statsdb.lua")
local PopupUtil    = loadModule("lib/popuputil.lua")
local NativeWidgets = loadModule("lib/native_widgets.lua")
local BookProgress = loadModule("lib/bookprogress.lua")
local ChapterInfo  = loadModule("lib/chapterinfo.lua")
local WordCount    = loadModule("lib/wordcount.lua")
-- Queries behind the two book-specific popups, kept apart from the widgets
-- that draw them, the same way the insights and records popups are split.
local BookStatsData    = loadModule("lib/book_stats_data.lua",    { StatsDb = StatsDb })
local BookCalendarData = loadModule("lib/book_calendar_data.lua", { StatsDb = StatsDb })

local SCREENSAVER_TYPE_VALUE = "readinginsights"

--[[
Update settings (Updates menu). Mirrors bookshelf.koplugin's approach
(bookshelf_updater.lua + Bookshelf:checkForUpdates, editDevBranch,
resetToStableRelease, backgroundUpdateCheck): lets the user pull new
plugin code straight from GitHub without an SSH push from a computer.

  readinginsights_dev_branch          empty for stable, branch name for
                                       the dev-branch install path
  readinginsights_last_install_source "release" or "branch:<name>"
  readinginsights_check_updates       boolean: silent wake-time check
]]--
local DEV_BRANCH_SETTING          = "readinginsights_dev_branch"
local LAST_INSTALL_SOURCE_SETTING = "readinginsights_last_install_source"
local CHECK_UPDATES_SETTING       = "readinginsights_check_updates"

local function readDevBranch()
    return Prefs.read(DEV_BRANCH_SETTING, "")
end

local function saveDevBranch(branch)
    Prefs.save(DEV_BRANCH_SETTING, branch)
end

local function readLastInstallSource()
    return Prefs.read(LAST_INSTALL_SOURCE_SETTING, "release")
end

local function saveLastInstallSource(source)
    Prefs.save(LAST_INSTALL_SOURCE_SETTING, source)
end

local function readCheckUpdates()
    return Prefs.isTrue(CHECK_UPDATES_SETTING)
end

local function saveCheckUpdates(value)
    if value then
        Prefs.makeTrue(CHECK_UPDATES_SETTING)
    else
        Prefs.makeFalse(CHECK_UPDATES_SETTING)
    end
end

--[[
Teaching KOReader's own core Screensaver module about the "readinginsights"
screensaver_type value, so that once it's selected in Settings > Screen >
Sleep screen, the core Power/Suspend codepath resolves it correctly on its
own - no runtime save-then-restore of screensaver_type spanning the actual
suspend/resume window, and therefore nothing that can be left stuck if a
session crashes mid-sleep.

Screensaver:setup() (called by core, straight off the raw Power/Suspend
input event, well before the "Suspend" event is ever broadcast to widgets)
normally just copies G_reader_settings' screensaver_type into
self.screensaver_type and resolves any fallbacks for a handful of
hardcoded values it knows about (e.g. "readingprogress" falling back to
"random_image" if the Statistics plugin isn't available - see core's own
screensaver.lua). It doesn't know "readinginsights", so left alone it
would just fall through every branch untouched.

This patch resolves our own value the same way core resolves its own
built-in ones, with one wrinkle: for the "book view falls back to Cover"
case, rather than reimplementing core's cover-mode resource setup
ourselves (image lookup, background mode, etc. - all internal to setup()),
it's simplest and most robust to let core's own logic do that work: swap
the *global* setting to "cover" for the duration of this single, synchronous
call to the original setup() (wrapped in pcall so the swap is always
undone, even if setup() itself errors), then put "readinginsights" straight
back before this function returns - well before "Suspend" is broadcast and
before the next suspend can possibly happen. That's a same-call-stack
round-trip, not a save-now/restore-later spanning an actual sleep, so
there's no crash-recovery bookkeeping needed the way the old override had.

Guarded by Screensaver._readinginsights_patched so re-instantiating this
plugin (book view + file manager both load it) only wraps setup() once.

Only applies to plain suspend (event == nil): poweroff/reboot use their
own separate sleep-screen resolution in core, which this plugin has never
hooked into and still doesn't.
]]--
local function patchCoreScreensaver()
    local Screensaver = require("ui/screensaver")
    if Screensaver._readinginsights_patched then return end
    Screensaver._readinginsights_patched = true

    -- Core calls Screensaver:cleanup() exactly once, when the sleep screen is
    -- really over: right away on wake-up, or only after the "Exit sleep
    -- screen" gesture / the configured delay (see ScreenSaverWidget:
    -- onCloseWidget and ScreenSaverLockWidget:onCloseWidget). That is the
    -- moment our own popups have to go away - not the Resume event, which
    -- comes much earlier when the wake-up is postponed.
    local orig_cleanup = Screensaver.cleanup
    Screensaver.cleanup = function(self, ...)
        local ret = orig_cleanup(self, ...)
        local close_ours = Screensaver._readinginsights_close
        Screensaver._readinginsights_close = nil
        if close_ours then pcall(close_ours) end
        return ret
    end

    local orig_setup = Screensaver.setup
    Screensaver.setup = function(self, event, event_message)
        if event ~= nil then
            return orig_setup(self, event, event_message)
        end
        local real_type = G_reader_settings:readSetting("screensaver_type")
        if real_type ~= SCREENSAVER_TYPE_VALUE then
            return orig_setup(self, event, event_message)
        end
        G_reader_settings:saveSetting("screensaver_type", "disable")
        local ok, err = pcall(orig_setup, self, event, event_message)
        G_reader_settings:saveSetting("screensaver_type", real_type)
        if not ok then
            error(err)
        end
    end
end

-- Every module below takes its dependencies as one named table rather than
-- as positional chunk arguments, so adding a module here can't shift what
-- an existing one receives. Load order is still bottom-up: nothing is
-- passed before it exists.
local Locale = loadModule("lib/locale.lua", { PluginUtil = PluginUtil })
-- Pure calendar arithmetic (days in a month), shared by the views below.
local DateUtil = loadModule("lib/dateutil.lua")
local _ = Locale._
local Colors = loadModule("lib/colors.lua", { Locale = Locale, PluginUtil = PluginUtil, Prefs = Prefs })
local Fonts  = loadModule("lib/fonts.lua",  { Locale = Locale, PluginUtil = PluginUtil, Prefs = Prefs })
local UI     = loadModule("lib/uikit.lua",  { Colors = Colors, PluginUtil = PluginUtil })

local ViewSettings  = loadModule("lib/insights_settings.lua", { Prefs = Prefs })
UI.bindSettings(ViewSettings)
local InsightsCache = loadModule("lib/insights_cache.lua")

-- The reader's hand-kept list of finished books (books with no rows in the
-- statistics DB at all), stored in its own file and counted into the
-- reading goal. Loaded before insights_data.lua, which adds its count to
-- every finished-book figure.
local ManualBooks   = loadModule("lib/manual_books.lua")

-- Star ratings of the books, read from the books' own sidecar files (the
-- statistics DB has none) - shown and sorted on in the book lists.
local Ratings       = loadModule("lib/ratings.lua")

-- The star rating popup (five stars in a row, tap or slide to set).
local RatingDialog = loadModule("widgets/ratingdialog.lua", { Locale = Locale })

-- The shared list widget every book list popup is drawn with: sort menu in
-- the title bar, paged rows, optional checkboxes and cancel/accept buttons.
local ListWidget = loadModule("widgets/booklistwidget.lua",
    { Locale = Locale, Prefs = Prefs })

local ChapterBar = loadModule("widgets/chapterbarwidget.lua",
    { Colors = Colors, Fonts = Fonts, UI = UI })

-- The donut (ring) chart shown in the "This book" section when the "Donut
-- chart" book section style is selected.
local Donut = loadModule("widgets/donutwidget.lua",
    { Colors = Colors })

-- The single-bar "skim" alternative to the chapter bar chart, drawn like
-- KOReader's own Skim dialog but in the plugin's colors.
local SkimBar = loadModule("widgets/skimbarwidget.lua",
    { Colors = Colors })

-- The insights popup's figures: streaks, yearly/monthly aggregates, the
-- last-week and 8-week series, all-time totals and the reading-goal count.
-- Kept apart from the popup that draws them (see lib/insights_data.lua).
local InsightsData = loadModule("lib/insights_data.lua",
    { Locale = Locale, StatsDb = StatsDb, Cache = InsightsCache, VS = ViewSettings,
      Manual = ManualBooks, Prefs = Prefs })

-- The three popups the insights view opens: its 8-week trend chart, the
-- reading heatmaps, and the book lists. Loaded before the view because it
-- receives them; the book lists get what they need from the view the other
-- way round, through BookList.bind() (see booklist_view.lua).
-- The "Cards" look of the 8-week trend popup.
local TrendCards = loadModule("views/cards_look/trend.lua",
    { Colors = Colors, UI = UI })
local Trend = loadModule("views/trend_view.lua",
    { Colors = Colors, Locale = Locale, VS = ViewSettings, TrendCards = TrendCards,
      NativeWidgets = NativeWidgets })
-- The "Cards" look of the Reading habits (heatmap) popup.
local HeatmapCards = loadModule("views/cards_look/heatmap.lua", {
    Locale = Locale, VS = ViewSettings, UI = UI, Data = InsightsData,
})
local Heatmap = loadModule("views/heatmap_view.lua", {
    Colors = Colors, Fonts = Fonts, Locale = Locale, VS = ViewSettings, UI = UI,
    Data = InsightsData, Cache = InsightsCache, HeatmapCards = HeatmapCards,
    NativeWidgets = NativeWidgets,
})
local BookList = loadModule("views/booklist_view.lua", {
    Colors = Colors, Locale = Locale, VS = ViewSettings, UI = UI,
    Data = InsightsData, Cache = InsightsCache,
    ListWidget = ListWidget, Manual = ManualBooks, Ratings = Ratings,
    RatingDialog = RatingDialog, BookStatsData = BookStatsData,
    NativeWidgets = NativeWidgets,
})

-- Records data (the queries + their cache) is loaded before the insights
-- view now, because the achievements module reads from it. The Records
-- popup that draws it is still wired up further below.
local RecordsData = loadModule("lib/records_data.lua", { StatsDb = StatsDb })

-- Global, all-time reading achievements: the data/persistence (lib) and the
-- list popup (view). Achievements evaluates from RecordsData + InsightsData;
-- the view only needs the data module and Locale. Both are handed to the
-- insights view so its reading-goal section can show the earned count and
-- open the list.
local Achievements = loadModule("lib/achievements.lua",
    { StatsDb = StatsDb, RecordsData = RecordsData, Data = InsightsData, Locale = Locale,
      DateUtil = DateUtil })
-- The "Cards" look of the achievements list.
local AchievementsCards = loadModule("views/cards_look/achievements.lua",
    { Locale = Locale, Colors = Colors, Fonts = Fonts, UI = UI })
local AchievementsView = loadModule("views/achievements_view.lua",
    { Achievements = Achievements, Locale = Locale, ListWidget = ListWidget,
      VS = ViewSettings, AchievementsCards = AchievementsCards,
      NativeWidgets = NativeWidgets, Fonts = Fonts })

-- The combined current/best streak popup with its full-history calendar,
-- opened both from the insights page's streak cells and straight from the
-- menu. Split out of insights_view.lua; it needs only the shared data/UI
-- modules, so it loads first and is handed to the insights view below.
-- Its day cells show the cover of the day's most-read book, read through
-- BookInfoData (the Book info popup's cover loader), so that is loaded first.
-- The on-disk cover thumbnail cache (lib/coverthumbs.lua) has no dependencies
-- and is loaded first: the Book info popup's cover loader uses it too.
local CoverThumbs  = loadModule("lib/coverthumbs.lua")
local BookInfoData = loadModule("lib/bookinfo_data.lua",
    { Locale = Locale, BookStatsData = BookStatsData, CoverThumbs = CoverThumbs })
-- The framed, rounded, shadowed cover look (Settings > Appearance > Covers):
-- drawn by widgets/coverframe.lua (the Book card plugin's widget) for the Book
-- info popup, the Reading calendar's days and the Reading shelf alike.
local CoverFrame   = loadModule("widgets/coverframe.lua", { Colors = Colors })
-- The "Cards" look of the Reading calendar (streak) popup.
local StreakCalendarCards = loadModule("views/cards_look/streak_calendar.lua",
    { Locale = Locale, Colors = Colors, UI = UI })
local StreakCalendar = loadModule("views/streak_calendar_view.lua", {
    Locale = Locale, Colors = Colors, Fonts = Fonts, UI = UI,
    Data = InsightsData, Prefs = Prefs, VS = ViewSettings,
    BookList = BookList, BookInfoData = BookInfoData, Ratings = Ratings,
    CoverFrame = CoverFrame, CoverThumbs = CoverThumbs, DateUtil = DateUtil,
    StreakCalendarCards = StreakCalendarCards,
    NativeWidgets = NativeWidgets,
})

-- Records: the queries and their cache (lib/records_data.lua, loaded above
-- with the achievements wiring) are separate from the popup that draws them.
-- Loaded here (moved up from below BookStatsData/BookCalendar) so the
-- Records popup class can be handed to Insights below - the insights
-- popup's hamburger menu opens it directly, the same way it already opens
-- Streak/Heatmap/AchievementsView.
local Records = loadModule("views/records_view.lua", {
    Locale = Locale, Colors = Colors, Fonts = Fonts, PopupUtil = PopupUtil,
    RecordsData = RecordsData, UI = UI, NativeWidgets = NativeWidgets,
})

-- The Book info popup: cover + title / author / series. Its data (authors
-- joined with a language-appropriate "and", the series line, the cover
-- image) lives in lib/bookinfo_data.lua; the cover's rounded, shadowed
-- frame is drawn by widgets/coverframe.lua (the Book card plugin's widget).
local BookInfo = loadModule("views/book_info_view.lua", {
    Locale = Locale, Colors = Colors, Fonts = Fonts, VS = ViewSettings,
    Data = BookInfoData, CoverFrame = CoverFrame,
    Ratings = Ratings, RatingDialog = RatingDialog, NativeWidgets = NativeWidgets,
})
-- A tap on a row of a book list opens this popup for that book (the lists
-- are loaded before it, so they get it handed over here).
BookList.bindBookInfo(BookInfo)

-- The year shelf: the covers of the books read in a year, month by month,
-- opened by tapping the year in the insights popup. It reads covers through
-- BookInfoData and opens the Book info popup (loaded just above) via BookList.
local YearShelf = loadModule("views/year_shelf_view.lua", {
    Locale = Locale, Colors = Colors, Fonts = Fonts, UI = UI,
    BookList = BookList, BookInfoData = BookInfoData, Ratings = Ratings,
    VS = ViewSettings, CoverFrame = CoverFrame, CoverThumbs = CoverThumbs,
})

-- The insights popup's header rows and charts, split out of insights_view.lua.
local InsightsHeaders = loadModule("views/insights_headers.lua", {
    Locale = Locale, Colors = Colors, UI = UI, Data = InsightsData,
    YearShelf = YearShelf,
})
-- The radar chart of the "Last 7 days" section (Cards look, Chart style =
-- Radar).
local Radar = loadModule("widgets/radarchartwidget.lua",
    { Colors = Colors })

local InsightsCharts = loadModule("views/insights_charts.lua", {
    Locale = Locale, Colors = Colors, UI = UI, VS = ViewSettings,
    Trend = Trend, DateUtil = DateUtil, Radar = Radar,
})

-- The values the insights popup shows, shared by its two looks.
local InsightsValues = loadModule("lib/insights_values.lua", { Locale = Locale, VS = ViewSettings })

-- The "Cards" look of the insights popup and its pages.
local InsightsCards = loadModule("views/cards_look/sections.lua", {
    Locale = Locale, Colors = Colors, VS = ViewSettings, UI = UI, Data = InsightsData,
    Achievements = Achievements, Streak = StreakCalendar,
    Charts = InsightsCharts, Headers = InsightsHeaders, Donut = Donut, Values = InsightsValues,
})
local InsightsPages = loadModule("views/cards_look/pages.lua", { Colors = Colors, UI = UI })

local Insights = loadModule("views/insights_view.lua", {
    Headers = InsightsHeaders, Charts = InsightsCharts,
    InsightsCards = InsightsCards, Pages = InsightsPages, Values = InsightsValues,
    Locale = Locale, Colors = Colors, Fonts = Fonts,
    PopupUtil = PopupUtil, VS = ViewSettings, Cache = InsightsCache, UI = UI,
    Trend = Trend, Heatmap = Heatmap, BookList = BookList, Data = InsightsData,
    Manual = ManualBooks, Achievements = Achievements, AchievementsView = AchievementsView,
    Prefs = Prefs, Streak = StreakCalendar, Records = Records,
    YearShelf = YearShelf, NativeWidgets = NativeWidgets,
})
-- The "Cards" look of the Book progress calendar.
local BookCalendarCards = loadModule("views/cards_look/book_calendar.lua", { Colors = Colors, UI = UI })
local BookCalendar = loadModule("views/book_calendar_view.lua", {
    Locale = Locale, Colors = Colors, Fonts = Fonts, Prefs = Prefs, VS = ViewSettings,
    BookProgress = BookProgress, UI = UI, CalendarData = BookCalendarData,
    DateUtil = DateUtil, BookCalendarCards = BookCalendarCards,
})
-- The "Cards" look of the Book progress popup.
local BookProgressCards = loadModule("views/cards_look/book_progress.lua", {
    Locale = Locale, Colors = Colors, Fonts = Fonts, VS = ViewSettings, UI = UI,
    ChapterBar = ChapterBar, SkimBar = SkimBar, Donut = Donut, Pages = InsightsPages,
})
local StatsPopup = loadModule("views/book_stats_view.lua", {
    Locale = Locale, Colors = Colors, Fonts = Fonts, Prefs = Prefs,
    BookProgress = BookProgress, BookCalendar = BookCalendar,
    ChapterInfo = ChapterInfo, ChapterBar = ChapterBar,
    Donut = Donut, SkimBar = SkimBar, UI = UI,
    BookStatsData = BookStatsData, VS = ViewSettings, BookCards = BookProgressCards,
    WordCount = WordCount,
})
-- The last book read, kept when a book is closed so the sleep screen can
-- draw the book popups from the file manager too (lib/lastbook.lua).
local LastBook = loadModule("lib/lastbook.lua",
    { StatsPopup = StatsPopup, BookInfoData = BookInfoData })
local Updater = loadModule("lib/updater.lua", { Locale = Locale })
local About   = loadModule("views/about.lua",
    { Locale = Locale, Updater = Updater, PopupUtil = PopupUtil })
local SectionOrder = loadModule("lib/section_order.lua", { Locale = Locale, VS = ViewSettings })
local Menu    = loadModule("lib/menu.lua", { Locale = Locale })

-- What the device shows while it sleeps: which popup (Insights by default,
-- or heatmap / streak / book calendar / book info / records) and what is
-- behind it (the book's cover, or a plain white/black page). Built
-- synchronously inside onSuspend below - see lib/sleepscreen.lua.
local SleepScreen = loadModule("lib/sleepscreen.lua", {
    Locale = Locale, Prefs = Prefs,
    Insights = Insights, Records = Records, Heatmap = Heatmap,
    Streak = StreakCalendar, BookCalendar = BookCalendar,
    StatsPopup = StatsPopup, BookInfo = BookInfo, BookInfoData = BookInfoData,
    InsightsData = InsightsData, LastBook = LastBook,
})

-- The sleep screen as an image file (PNG / JPG / BMP) that keeps itself up
-- to date: for Android (system wallpaper) and PocketBook (power-off / boot
-- logo), where KOReader's own sleep screen never shows - lib/imageexport.lua.
local ImageExport = loadModule("lib/imageexport.lua", {
    Locale = Locale, Prefs = Prefs, SleepScreen = SleepScreen,
})

-- Seconds to wait after a book has finished opening before exporting, so the
-- Statistics plugin has loaded the book's data first.
local OPEN_EXPORT_DELAY = 3

-- The ReaderUI of the book being read, for the timer (which can fire from
-- either plugin instance and must not hold on to a UI that has been closed).
-- Set when a book is ready, dropped when it closes; nil in the file manager,
-- where the book popups fall back to the last book read.
local export_ui = nil

--[[
Plugin wiring.

is_doc_only = false, so KOReader instantiates this plugin both while
reading a book (self.ui = ReaderUI) and in the file browser
(self.ui = FileManager). The insights popup works in both contexts; the
stats popup needs an open document, so it's only offered/registered where
self.ui.document is present (i.e. in Reader view).
]]--
local ReadingInsights = WidgetContainer:extend{
    name = "readinginsights",
    is_doc_only = false,
}

function ReadingInsights:onDispatcherRegisterActions()
    Dispatcher:registerAction("reading_insights_popup", {
        category = "none",
        event    = "ShowReadingInsightsPopup",
        title    = _("Reading insights: all time statistics"),
        general  = true,
    })
    -- reader = true (not general): only assignable to gestures/shortcuts
    -- while in book view, matching the popup's book-only requirement.
    Dispatcher:registerAction("reading_stats_popup", {
        category = "none",
        event    = "ShowReadingStatsPopup",
        title    = _("Reading insights: current book progress"),
        reader   = true,
    })
    -- reader = true: opens the Book progress calendar directly (see
    -- BookCalendar.show in book_calendar_view.lua), skipping the
    -- "This book" popup - lets a gesture/shortcut jump straight to the
    -- calendar instead of needing to tap through the progress row first.
    Dispatcher:registerAction("reading_calendar_popup", {
        category = "none",
        event    = "ShowBookCalendarPopup",
        title    = _("Reading insights: book progress calendar"),
        reader   = true,
    })
    -- reader = true: the Book info popup (cover, title, author, series)
    -- needs the open book, so - like the two actions above - it is only
    -- assignable in book view.
    Dispatcher:registerAction("reading_book_info_popup", {
        category = "none",
        event    = "ShowBookInfoPopup",
        title    = _("Reading insights: book info"),
        reader   = true,
    })
    -- general = true (not reader): records are personal, all-time data
    -- not tied to any open book, so this action (and therefore any
    -- gesture/shortcut assigned to it) is available in both Reader view
    -- and the File manager, same as reading_insights_popup above.
    Dispatcher:registerAction("reading_records_popup", {
        category = "none",
        event    = "ShowReadingRecordsPopup",
        title    = _("Reading insights: records"),
        general  = true,
    })
    -- general = true: achievements are global, all-time data, so this is
    -- assignable everywhere, same as the records action above.
    Dispatcher:registerAction("reading_achievements_popup", {
        category = "none",
        event    = "ShowReadingAchievements",
        title    = _("Reading insights: achievements"),
        general  = true,
    })
    -- general = true: the current/best streak popup is global, all-time
    -- data, not tied to any open book, so this is assignable everywhere,
    -- same as the records/achievements actions above. The popup itself
    -- already existed (onShowReadingStreakPopup, used by the Tools-menu
    -- "Show Reading streak" entry) - this just also exposes it as a
    -- gesture/shortcut target.
    Dispatcher:registerAction("reading_streak_popup", {
        category = "none",
        event    = "ShowReadingStreakPopup",
        title    = _("Reading insights: reading calendar"),
        general  = true,
    })
    -- general = true: the Reading shelf (the covers of a year's books) is
    -- built from all-time reading data, not tied to any open book, so it is
    -- assignable everywhere too.
    Dispatcher:registerAction("reading_shelf_popup", {
        category = "none",
        event    = "ShowReadingShelfPopup",
        title    = _("Reading insights: reading shelf"),
        general  = true,
    })
    -- general = true: the heatmap is built from all-time reading data (see
    -- onShowReadingHeatmapPopup below), not tied to any open book, so this
    -- is assignable everywhere too.
    Dispatcher:registerAction("reading_heatmap_popup", {
        category = "none",
        event    = "ShowReadingHeatmapPopup",
        title    = _("Reading insights: reading habits"),
        general  = true,
    })
end

--[[
Add "Reading insights" as a genuine selectable entry directly inside
KOReader's own Settings > Screen > Sleep screen > Wallpaper radio group
(alongside "Document cover", "Random image", etc.), instead of only
inside this plugin's own Tools menu.

Core builds that submenu like this (readermenu.lua / filemanagermenu.lua):

    if Device:supportsScreensaver() then
        local screensaver_sub_item_table = dofile("frontend/ui/elements/screensaver_menu.lua")
        ...
        self.menu_items.screensaver = { ..., sub_item_table = screensaver_sub_item_table }
    end

Note it's dofile(), not require() - core deliberately re-executes that
file fresh every time the menu is (re)built, rather than caching it as a
module. That means we can't reach the finished menu_items.screensaver
table reliably from our own addToMainMenu() (its presence there depends
on load order between plugins, which isn't guaranteed - see this
version's changelog/commit message for the concrete failure this used to
hit). What we *can* do reliably is hook the dofile() call itself: wrap the
global dofile so that, only for this one specific path, the table it
returns gets our entry appended before core ever touches it. That
guarantees our entry is baked into menu_items.screensaver.sub_item_table
itself, however and whenever core assembles it - no dependence on plugin
order at all.

If a device build never calls dofile() on that path in the first place
(Device:supportsScreensaver() returning false - a real, documented
KOReader limitation on some devices/platforms, unrelated to this plugin -
see e.g. koreader/koreader issues #13877, #14139, #2198), this patch
simply never fires, same as core's own Sleep screen menu never appearing
for that device either. The Tools > Reading insights > Settings > "Use as
sleep screen" quick toggle remains available either way.
]]--
local function patchScreensaverMenuBuilder()
    if _G._readinginsights_dofile_patched then return end
    _G._readinginsights_dofile_patched = true

    local orig_dofile = dofile
    _G.dofile = function(path, ...)
        local result = orig_dofile(path, ...)
        if type(path) == "string" and path:match("ui/elements/screensaver_menu%.lua$")
                and type(result) == "table" then
            local our_entry = {
                text = _("Reading insights"),
                keep_menu_open = true,
                radio = true,
                checked_func = function()
                    return G_reader_settings:readSetting("screensaver_type") == SCREENSAVER_TYPE_VALUE
                end,
                callback = function()
                    G_reader_settings:saveSetting("screensaver_type", SCREENSAVER_TYPE_VALUE)
                end,
            }

            --[[
            core's screensaver_menu.lua returns a *top-level* table with just
            two entries - "Wallpaper" and "Sleep screen message" - each with
            its own sub_item_table. The actual radio group we want to join
            ("Document cover", "Random image", "Leave screen as-is", etc.,
            all built via that file's local genMenuItem() helper, which
            always sets radio = true) lives *inside* the "Wallpaper" entry's
            sub_item_table, not at this top level. Simply appending to
            `result` (the old approach) therefore landed our entry as a
            sibling of "Wallpaper" itself, one level too high.

            So: walk `result`'s entries looking for the first one whose own
            sub_item_table contains a contiguous run of radio = true items
            (that's "Wallpaper"), then insert our entry right before that
            run's separator-marked item (core flags the last radio item -
            currently "Leave screen as-is" - with separator = true to draw
            the divider before the non-radio settings below it). That keeps
            "Reading insights" grouped with the other wallpaper choices and
            the divider trailing after all of them, exactly where core's own
            options live, without hard-coding index numbers or exact label
            text that could change between KOReader versions.
            ]]--
            local inserted = false
            for _, entry in ipairs(result) do
                if type(entry) == "table" and type(entry.sub_item_table) == "table" then
                    local items = entry.sub_item_table
                    local insert_at = nil
                    for i, item in ipairs(items) do
                        if type(item) == "table" and item.radio then
                            if item.separator then
                                insert_at = i
                                break
                            end
                        elseif insert_at == nil and i > 1 then
                            -- Ran into the end of a radio block with no
                            -- separator-flagged item (shouldn't normally
                            -- happen, but just in case) - insert here.
                            insert_at = i
                            break
                        end
                    end
                    if insert_at then
                        table.insert(items, insert_at, our_entry)
                        inserted = true
                        break
                    end
                end
            end

            -- Fallback: if core ever restructures this menu so the Wallpaper
            -- radio group can't be located this way, append at the top level
            -- as before, so the option never disappears entirely - it'll
            -- just be a sibling of "Wallpaper" again instead of inside it.
            if not inserted then
                table.insert(result, our_entry)
            end
        end
        return result
    end
end

-- KOReader's menu rows have no icon field, but every row keeps an empty
-- checkmark slot on the left. Rows carrying readinginsights_icon (our popup
-- entries, lib/menu.lua) get that icon drawn in the slot instead.
-- TouchMenuItem is local to touchmenu.lua, so the rows are patched right
-- after TouchMenu:updateItems() builds them.
local function patchMenuIcons()
    if _G._readinginsights_menu_icons_patched then return end
    _G._readinginsights_menu_icons_patched = true

    local TouchMenu = require("ui/widget/touchmenu")
    local orig_updateItems = TouchMenu.updateItems
    TouchMenu.updateItems = function(menu, ...)
        local result = orig_updateItems(menu, ...)
        if not ViewSettings.Opt.readMenuIcons() then return result end
        for _idx, row in ipairs(menu.item_group or {}) do
            local name = type(row) == "table" and row.item and row.item.readinginsights_icon
            -- item_frame > HorizontalGroup > CenterContainer > checkmark
            local slot = name and row.item_frame and row.item_frame[1] and row.item_frame[1][1]
            if slot and slot[1] and slot.dimen then
                local ok, icon = pcall(UI.menuIcon, name, row.face, slot.dimen.w)
                if ok and icon then
                    slot[1]:free()
                    slot[1] = icon
                else
                    logger.warn("ReadingInsights: menu icon failed:", name, icon)
                end
            end
        end
        return result
    end
end

function ReadingInsights:init()
    -- One-time migration: remove the flat-layout files (colors.lua,
    -- stats_view.lua, l10n/, ...) left behind on disk when an in-app update
    -- unpacked this folder-structured release on top of an older flat one -
    -- see Updater.cleanupLegacyFiles(). Guarded so it runs at most once per
    -- KOReader session even though this plugin instantiates twice (Reader
    -- view + File manager); the guard resets on restart, so a transient
    -- failure is retried next launch. Fully pcall-guarded inside, so it can
    -- never block the plugin from loading.
    if not _G._readinginsights_legacy_cleaned then
        _G._readinginsights_legacy_cleaned = true
        Updater.cleanupLegacyFiles()
    end

    -- Teach core's Screensaver module about the "readinginsights"
    -- screensaver_type value (see patchCoreScreensaver() above). Safe to
    -- call from both the Reader-view and File-manager instantiations of
    -- this plugin - it's a no-op after the first call.
    patchCoreScreensaver()

    -- Bake our entry into core's own Sleep screen menu at the source (see
    -- patchScreensaverMenuBuilder() above). Also safe to call from both
    -- instantiations - no-op after the first call.
    patchScreensaverMenuBuilder()

    patchMenuIcons()

    self.ui.menu:registerToMainMenu(self)
    self:onDispatcherRegisterActions()
    -- Image export (lib/imageexport.lua): resume the periodic refresh if it
    -- was left on from a previous session. Guarded by a global flag so only
    -- one of the reader / file manager instantiations runs the timer.
    self:_startImageExportTimer()
    -- Silent wake-time check also fires once at startup (opt-in via
    -- "Notify on wake when update available"), so a newly-available update
    -- can surface without waiting for the first suspend/resume cycle.
    self:backgroundUpdateCheck()
    -- Force this plugin's entry to the top of the Tools menu
    -- (both in Reader view and in the File manager)
    UIManager:scheduleIn(1, function()
        local function forceFirst(module_path_new, module_path_old)
            local ok_new, order_module = pcall(require, module_path_new)
            if not ok_new then
                local ok_old, res_old = pcall(require, module_path_old)
                if ok_old then order_module = res_old end
            end
            if order_module then
                if order_module.insertSorted then
                    order_module.insertSorted("tools", "reading_insights_popup", 1)
                elseif order_module.tools then
                    for i, v in ipairs(order_module.tools) do
                        if v == "reading_insights_popup" then
                            table.remove(order_module.tools, i)
                            break
                        end
                    end
                    table.insert(order_module.tools, 1, "reading_insights_popup")
                end
            end
        end

        forceFirst("ui/elements/reader_menu_order", "apps/reader/modules/readermenuorder")
        forceFirst("ui/elements/filemanager_menu_order", "apps/filemanager/modules/filemanagermenuorder")
    end)
end

-- True only when there's a book currently open (Reader view, not File manager).
function ReadingInsights:_hasOpenDocument()
    return self.ui ~= nil and self.ui.document ~= nil
end

-- True when this suspend should show the Reading insights popup itself,
-- i.e. screensaver_type is our value.
function ReadingInsights:_screensaverShouldShow()
    return G_reader_settings:readSetting("screensaver_type") == SCREENSAVER_TYPE_VALUE
end

-- Moves core's sleep screen widgets (the "Sleep screen message" and the
-- "Exit sleep screen" gesture lock) to the top of UIManager's window stack,
-- above our own modal popups, and makes the message transparent so that our
-- page stays visible under it (core would otherwise paint its background
-- over the whole screen and skip painting everything below).
local function raiseCoreScreensaverWidgets()
    local Screensaver = require("ui/screensaver")
    local stack = UIManager._window_stack
    if type(stack) ~= "table" then return end
    local message, lock = Screensaver.screensaver_widget, Screensaver.screensaver_lock_widget
    if message then
        message.covers_fullscreen = false
        pcall(function() if message[1] then message[1].background = nil end end)
    end
    for _, w in ipairs({ message or false, lock or false }) do
        if w then
            for i = #stack, 1, -1 do
                if stack[i].widget == w then
                    table.insert(stack, table.remove(stack, i))
                    break
                end
            end
        end
    end
    if message then UIManager:setDirty(message, "full") end
end

--[[
Sleep-screen integration.

"Reading insights" is a genuine selectable entry in KOReader's own
Settings > Screen > Sleep screen menu (see addToMainMenu() below), backed
by patchCoreScreensaver() teaching core's Screensaver module to recognize
it. Core's own Screensaver:show() (which runs off the raw Power/Suspend
input event, before the "Suspend" event below is even broadcast) already
resolved screensaver_type == "disable" for this case by the time we get
here - see patchCoreScreensaver() - so it painted nothing, and this is
free to show the actual popup without racing or flashing against it.

The popup is created with readonly = true so a stray tap, swipe-down, or
the wake key itself can't dismiss it early while the device is still
"asleep"; onResume below is what actually closes it again.
]]--
function ReadingInsights:onSuspend()
    -- Refresh the exported image first, whatever the sleep screen setting is:
    -- on Android / PocketBook that file is what ends up being shown.
    if ImageExport.isEnabled() then
        local ok, err = ImageExport.write(self.ui, true)
        if not ok then logger.warn("ReadingInsights: image export on suspend failed:", err) end
    end
    if not self:_screensaverShouldShow() then return end
    if self._screensaver_widgets then return end -- already showing
    if Device:hasEinkScreen() then
        Screen:clear()
        Screen:refreshFull(0, 0, Screen:getWidth(), Screen:getHeight())
    end
    -- Runs every query and paints the page before returning (see
    -- lib/sleepscreen.lua): core only schedules the actual suspend after
    -- this event has been handled, so nothing is left half-drawn.
    -- before_paint: KOReader's own "Sleep screen message" widget and the
    -- "Exit sleep screen" gesture lock widget were shown first (core runs
    -- before this event) and our popups are modal too, so they landed ABOVE
    -- them: the message was hidden (and only flashed up when the popups were
    -- closed) and the gesture lock never saw the gesture. Put core's widgets
    -- back on top before the one and only repaint.
    local ok, shown = pcall(SleepScreen.show, self.ui, raiseCoreScreensaverWidgets)
    if ok then
        self._screensaver_widgets = shown
        local Screensaver = require("ui/screensaver")
        Screensaver._readinginsights_close = function() self:_closeSleepScreen() end
    else
        logger.warn("ReadingInsights: sleep screen failed:", tostring(shown))
    end
end

-- A book was just read: its rating may have been set in KOReader's own book
-- status page, which the plugin does not see. Drop the quick map so the next
-- list shows the current value. (Nothing is rebuilt here, the next lookup
-- does it; and the event is not consumed.)
function ReadingInsights:onCloseDocument()
    if Ratings and Ratings.refresh then Ratings.refresh() end
    -- The book is still open at this point: keep what its popups show, for
    -- the sleep screen in the file manager.
    if self:_hasOpenDocument() then pcall(LastBook.capture, self.ui) end
    self:_cancelOpenExport()
    if ImageExport.isEnabled() and self:_hasOpenDocument() then
        self:refreshExportedImage(true)
    end
    export_ui = nil
end

-- ---------------------------------------------------------------------------
-- Image export (lib/imageexport.lua): the sleep screen as a PNG / JPG / BMP
-- file, refreshed on a timer and on the events below, for use outside
-- KOReader's own sleep screen (chiefly: as the Android wallpaper, or the
-- PocketBook power-off / boot logo). It is drawn offscreen, so refreshing it
-- while reading never shows anything.
-- ---------------------------------------------------------------------------

function ReadingInsights:refreshExportedImage(quiet)
    -- `not quiet` = the user asked for it: also let PocketBook adopt the boot logo.
    local ok, err = ImageExport.write(self.ui, not quiet)
    if not quiet then
        if ok then
            UIManager:show(InfoMessage:new{ text = _("Image updated."), timeout = 2 })
        else
            UIManager:show(InfoMessage:new{
                text = err or _("Could not update the image."),
                timeout = 3,
            })
        end
    elseif not ok then
        logger.warn("ReadingInsights: image export failed:", err)
    end
    return ok
end

function ReadingInsights:_scheduleImageExportTimer()
    if not ImageExport.isEnabled() then
        _G._readinginsights_export_timer_active = false
        return
    end
    UIManager:scheduleIn(ImageExport.interval(), function()
        if not ImageExport.isEnabled() then
            _G._readinginsights_export_timer_active = false
            return
        end
        local ui = export_ui
        if ui and not ui.document then ui = nil end
        local ok, err = ImageExport.write(ui)
        if not ok then logger.warn("ReadingInsights: periodic image export failed:", err) end
        self:_scheduleImageExportTimer()
    end)
end

function ReadingInsights:_startImageExportTimer()
    if _G._readinginsights_export_timer_active then return end
    if not ImageExport.isEnabled() then return end
    _G._readinginsights_export_timer_active = true
    self:_scheduleImageExportTimer()
end

-- Export once right after a book has been opened (not only on the timer), so
-- the picture shows the book you just started. Delayed slightly, and
-- cancelled if the book is closed again before it fires.
function ReadingInsights:_cancelOpenExport()
    if self._open_export_task then
        UIManager:unschedule(self._open_export_task)
        self._open_export_task = nil
    end
end

function ReadingInsights:onReaderReady()
    self:_cancelOpenExport()
    export_ui = self.ui
    if not (ImageExport.isEnabled() and ImageExport.exportOnOpen()) then return end
    local ui = self.ui
    self._open_export_task = function()
        self._open_export_task = nil
        if not (ImageExport.isEnabled() and ImageExport.exportOnOpen()) then return end
        if not (ui and ui.document) then return end
        self:refreshExportedImage(true)
    end
    UIManager:scheduleIn(OPEN_EXPORT_DELAY, self._open_export_task)
end

-- The submenu: Tools > Reading insights > Settings > Image export.
function ReadingInsights:_imageExportSubItems()
    local outer = self
    local items = {
        {
            text = _("Save as image, kept up to date"),
            checked_func = ImageExport.isEnabled,
            keep_menu_open = true,
            callback = function()
                local turning_on = not ImageExport.isEnabled()
                ImageExport.setEnabled(turning_on)
                if turning_on then
                    outer:_startImageExportTimer()
                    outer:refreshExportedImage(true)
                end
            end,
            separator = true,
        },
        {
            text = _("On Android, KOReader's own sleep screen never shows, because "
                .. "locking the screen hands over to Android's own lock screen. "
                .. "Turn this on and Reading insights keeps a picture of the sleep "
                .. "screen (same content and background as set under Sleep screen) "
                .. "on disk, refreshed automatically; set that picture as your "
                .. "Android wallpaper the normal way, or point a wallpaper-changer "
                .. "app at the folder below."),
            enabled = false,
            separator = true,
        },
        {
            text = _("Also save when opening a book"),
            checked_func = ImageExport.exportOnOpen,
            enabled_func = ImageExport.isEnabled,
            keep_menu_open = true,
            callback = function()
                ImageExport.setExportOnOpen(not ImageExport.exportOnOpen())
            end,
        },
        {
            text_func = function()
                return _("Image format") .. ": " .. ImageExport.formatLabel()
            end,
            enabled_func = ImageExport.isEnabled,
            sub_item_table_func = function()
                return ImageExport.buildFormatMenu(function()
                    outer:refreshExportedImage(true)
                end)
            end,
        },
        {
            text_func = function()
                return _("Refresh interval") .. ": " .. ImageExport.intervalLabel()
            end,
            enabled_func = ImageExport.isEnabled,
            sub_item_table_func = function() return ImageExport.buildIntervalMenu() end,
        },
        {
            text_func = function()
                local custom = Prefs.read(ImageExport.SETTING_SAVE_PATH, "")
                if type(custom) == "string" and custom ~= "" then
                    return _("Also copy to folder") .. ": " .. custom
                end
                return _("Also copy to a shared folder\xE2\x80\xA6")
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                UIManager:show(ImageExport.buildPathChooser(function(path)
                    outer:refreshExportedImage(false)
                    local msg = _("Image will also be copied to:\n{path}\n\nOn Android, point your system wallpaper picker (or a wallpaper-changer app) at this folder.")
                    UIManager:show(InfoMessage:new{
                        text = (msg:gsub("{path}", function() return path end)),
                        timeout = 6,
                    })
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end))
            end,
        },
        {
            text = _("Stop copying to that extra folder"),
            enabled_func = function() return ImageExport.customFile() ~= nil end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                ImageExport.clearCustomPath()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end,
            separator = true,
        },
        {
            text = _("Save image now"),
            keep_menu_open = true,
            callback = function() outer:refreshExportedImage(false) end,
        },
        {
            text_func = function()
                local msg = _("Image saved to: {path}")
                return (msg:gsub("{path}", function() return ImageExport.outputFile() end))
            end,
            enabled = false,
        },
    }

    -- Only offered on PocketBook devices (elsewhere the option is hidden).
    if ImageExport.isPocketBook() then
        table.insert(items, #items - 1, {
            text = _("Also save as PocketBook power-off / boot logo"),
            checked_func = ImageExport.pocketBookEnabled,
            enabled_func = ImageExport.isEnabled,
            keep_menu_open = true,
            callback = function()
                ImageExport.setPocketBookEnabled(not ImageExport.pocketBookEnabled())
                if ImageExport.pocketBookEnabled() then outer:refreshExportedImage(false) end
            end,
        })
    end
    return items
end

-- Closes our sleep screen popups (once; safe to call repeatedly).
function ReadingInsights:_closeSleepScreen()
    local widgets = self._screensaver_widgets
    self._screensaver_widgets = nil
    require("ui/screensaver")._readinginsights_close = nil
    if widgets then SleepScreen.close(widgets) end
end

function ReadingInsights:onResume()
    if self._screensaver_widgets then
        -- When core is still holding the sleep screen (the message, or the
        -- gesture lock waiting for "Exit sleep screen", or a delayed close),
        -- it is NOT over yet: Screensaver:cleanup() (hooked above) closes our
        -- popups when it is. Closing them here made the file manager appear
        -- straight away and left the exit gesture with nothing to exit.
        local Screensaver = require("ui/screensaver")
        if not (Screensaver.screensaver_widget or Screensaver.screensaver_lock_widget
                or Screensaver.delayed_close) then
            self:_closeSleepScreen()
        end
    end
    -- Wake-from-sleep also fires a silent background update check, mirroring
    -- bookshelf.koplugin. Updater's own 1-hour internal cache prevents
    -- wake-spam.
    self:backgroundUpdateCheck()
end

-- ---------------------------------------------------------------------------
-- Updates / dev-branch install
-- ---------------------------------------------------------------------------
-- Mirrors bookshelf.koplugin's update flow (lib/bookshelf_updater.lua +
-- Bookshelf:checkForUpdates, editDevBranch, resetToStableRelease,
-- backgroundUpdateCheck). Lets the user bring new plugin code onto the
-- device without an SSH push from a computer - useful when away from the
-- home network.

-- Branch-aware update entry: if a dev branch is configured, install that
-- branch's latest tip (no release needed). Otherwise hit the GitHub
-- releases API and offer the latest stable. Both paths share the same
-- download / unpack / restart-prompt pipeline inside Updater.install.
function ReadingInsights:checkForUpdates()
    local branch = readDevBranch()
    if branch ~= "" then
        Updater.installBranch(branch, function()
            saveLastInstallSource("branch:" .. branch)
        end)
    else
        Updater.check(function()
            saveLastInstallSource("release")
        end)
    end
end

-- Open a single-line dialog to set / change / clear the dev branch.
function ReadingInsights:editDevBranch(touchmenu_instance)
    local InputDialog = require("ui/widget/inputdialog")
    local dlg
    dlg = InputDialog:new{
        title       = _("Development branch"),
        input       = readDevBranch(),
        input_hint  = _("Branch name (leave empty for stable)"),
        buttons = {{
            {
                text     = _("Cancel"),
                id       = "close",
                callback = function() UIManager:close(dlg) end,
            },
            {
                text             = _("Save"),
                is_enter_default = true,
                callback         = function()
                    local raw = dlg:getInputText() or ""
                    local trimmed = raw:gsub("^%s+", ""):gsub("%s+$", "")
                    saveDevBranch(trimmed)
                    UIManager:close(dlg)
                    if touchmenu_instance and touchmenu_instance.updateItems then
                        touchmenu_instance:updateItems()
                    end
                end,
            },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- Clear dev branch + install latest stable release. Used when escaping a
-- broken branch back to a known-good release.
function ReadingInsights:resetToStableRelease()
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = _("This will clear the development branch setting and install the latest stable release of Reading insights, then restart KOReader. Continue?"),
        ok_text = _("Reset"),
        ok_callback = function()
            saveDevBranch("")
            Updater.installLatestStable(function()
                saveLastInstallSource("release")
            end)
        end,
    })
end

-- Silent background poll: checks at most once an hour, only when the user
-- has opted in via "Notify on wake when update available". Surfaces a
-- short notification if a newer release tag is found.
function ReadingInsights:backgroundUpdateCheck()
    if not readCheckUpdates() then return end
    Updater.checkBackground(function(ver)
        local Notification = require("ui/widget/notification")
        Notification:notify(_("Reading insights update available: v") .. ver,
            Notification.SOURCE_ALWAYS_SHOW)
    end)
end

-- Drill-down menu for the in-app updater: a "Notify" toggle, a primary
-- update row that auto-relabels when an update is queued, and a
-- "Developer updates" pocket for the dev-branch picker + reset-to-stable.
--
-- Reads every value fresh from G_reader_settings (via readDevBranch() /
-- readLastInstallSource() / readCheckUpdates()) rather than caching on
-- self: this plugin runs one instance per context (Reader and File
-- manager, is_doc_only = false), and both build this same menu, so a
-- self-cached value edited in one instance would go stale in the other
-- until the next restart. Same reasoning as the screensaver-mode settings
-- above.
function ReadingInsights:_updateSubItems()
    local outer = self
    return {
        {
            text         = _("Notify on wake when update available"),
            checked_func = function() return readCheckUpdates() end,
            callback     = function()
                saveCheckUpdates(not readCheckUpdates())
            end,
        },
        {
            text_func = function()
                local current   = Updater.getInstalledVersion()
                local available = Updater.getAvailableUpdate()
                local source    = readLastInstallSource()
                local source_suffix = ""
                local branch_inner  = ""
                if source ~= "release" then
                    local branch = source:match("^branch:(.+)$") or source
                    source_suffix = " (branch: " .. branch .. ")"
                    branch_inner  = ", branch: " .. branch
                end
                if available then
                    return _("Update available") .. ": v" .. current .. source_suffix
                        .. " \xE2\x86\x92 v" .. available
                end
                return _("Check for updates") .. " (v" .. current .. branch_inner .. ")"
            end,
            keep_menu_open = true,
            callback = function() outer:checkForUpdates() end,
        },
        {
            text = _("Developer updates"),
            sub_item_table = {
                {
                    text_func = function()
                        local b = readDevBranch()
                        if b == "" then return _("Development branch") end
                        return _("Development branch") .. ": " .. b
                    end,
                    keep_menu_open = true,
                    callback = function(touchmenu_instance)
                        outer:editDevBranch(touchmenu_instance)
                    end,
                },
                {
                    text_func = function()
                        local b = readDevBranch()
                        if b == "" then return _("Check for updates") end
                        return _("Install branch") .. ": " .. b
                    end,
                    keep_menu_open = true,
                    callback = function() outer:checkForUpdates() end,
                },
                {
                    text           = _("Reset to latest stable release"),
                    keep_menu_open = true,
                    callback       = function() outer:resetToStableRelease() end,
                },
                {
                    -- Disabled status row: shows "Installed: vX (release)" /
                    -- "(branch: foo)". Tap is a no-op via enabled_func=false.
                    text_func = function()
                        local current = Updater.getInstalledVersion()
                        local source  = readLastInstallSource()
                        if source == "release" then
                            return _("Installed: v") .. current .. " (release)"
                        end
                        local branch = source:match("^branch:(.+)$") or source
                        return _("Installed: v") .. current .. " (branch: " .. branch .. ")"
                    end,
                    enabled_func   = function() return false end,
                    keep_menu_open = true,
                },
            },
        },
    }
end

function ReadingInsights:onShowReadingInsightsPopup()
    local popup = Insights.Popup:new{ ui = self.ui }
    UIManager:show(popup)
    return true
end

-- KOReader's PluginLoader calls this when the user ticks "Also delete plugin
-- settings" while removing this plugin from Plugin management. By the time we
-- run, the koplugin folder is already purged, which is why Cleanup was loaded
-- (and kept) at startup. What it removes is listed in lib/cleanup.lua.
function ReadingInsights:deletePluginSettings()
    Cleanup.deletePluginSettings(SCREENSAVER_TYPE_VALUE)
end

-- General, like onShowReadingInsightsPopup above: works in both Reader
-- view and the File manager, since none of the Records data is tied to a
-- specific open book.
function ReadingInsights:onShowReadingRecordsPopup()
    local popup = Records.Popup:new{ ui = self.ui }
    UIManager:show(popup)
    return true
end

-- General, like the Records popup above: the current/best streak popup is
-- global all-time data, not tied to any open book, so it opens in both Reader
-- view and the File manager. Same combined popup the insights page's streak
-- cells open (views/insights_view.lua's showStreaksPopup).
function ReadingInsights:onShowReadingStreakPopup()
    Insights.showStreaks()
    return true
end

-- General, like the streak popup above: the Reading shelf shows the covers of
-- the books read in a year, so it opens in both Reader view and the File
-- manager, straight on the current year (the same window a tap on the year in
-- the Reading insights popup opens - views/insights_view.lua's showYearShelf).
function ReadingInsights:onShowReadingShelfPopup()
    Insights.showYearShelf{ ui = self.ui }
    return true
end

-- Backs onShowReadingHeatmapPopup below. Identical to
-- ReadingInsightsPopup:getDailyReadingDataForRange in views/insights_view.lua
-- (which Heatmap.Popup normally calls on the open insights popup instance):
-- a { ["YYYY-MM-DD"] = seconds_read } map for the inclusive date range,
-- built from InsightsData.getDailyReadingData one calendar year at a time.
-- Duplicated rather than shared because the insights view doesn't expose it
-- as a standalone function - only as a method on a popup instance that, for
-- a gesture/shortcut opening the heatmap directly, doesn't exist yet.
local function heatmapGetDailyReadingDataForRange(_self, start_t, end_t, shared_conn)
    local year_start = tonumber(os.date("%Y", start_t))
    local year_end   = tonumber(os.date("%Y", end_t))
    local start_str  = os.date("%Y-%m-%d", start_t)
    local end_str    = os.date("%Y-%m-%d", end_t)

    local merged = {}
    for year = year_start, year_end do
        local year_map = InsightsData.getDailyReadingData(year, shared_conn)
        for dstr, seconds in pairs(year_map) do
            if dstr >= start_str and dstr <= end_str then
                merged[dstr] = seconds
            end
        end
    end
    return merged
end

-- General, like the Records/Streak popups above: the heatmap is built from
-- all-time reading data, not tied to any open book, so it opens in both
-- Reader view and the File manager. Same full-screen popup the insights
-- page's "All time" header opens (views/insights_view.lua's
-- showReadingHeatmap) - Heatmap.Popup only ever calls
-- getDailyReadingDataForRange on the "popup_self" it's given, so a minimal
-- stand-in table with just that one method (heatmapGetDailyReadingDataForRange
-- above) is enough to open it directly, without going through the insights
-- popup first.
function ReadingInsights:onShowReadingHeatmapPopup()
    -- Same stale-cache proxy views/insights_view.lua's showReadingHeatmap
    -- uses: no way to time a blocking call before making it, so a miss on
    -- the exact mirrors getHeatmapData checks is the best available signal
    -- that this open is about to run the full calendar + day-part queries
    -- synchronously on the UI thread instead of returning instantly.
    local start_t, end_t = Heatmap.getHeatmapPeriodRange(0)
    local key = os.date("%Y-%m-%d", start_t) .. ".." .. os.date("%Y-%m-%d", end_t)
    local cache_hit = InsightsCache.ENABLE_CACHE
        and InsightsCache._stale_daily_map[key] and InsightsCache._stale_weekday_hour_map[key]

    local popup_self = { getDailyReadingDataForRange = heatmapGetDailyReadingDataForRange }

    if cache_hit then
        UIManager:show(Heatmap.Popup:new{ popup_self = popup_self, periods_back = 0 })
        return true
    end

    local msg = InfoMessage:new{ text = _("Loading data…") }
    UIManager:show(msg)
    UIManager:scheduleIn(0.1, function()
        UIManager:show(Heatmap.Popup:new{ popup_self = popup_self, periods_back = 0 })
        UIManager:close(msg)
    end)
    return true
end

-- General, like the Records popup above: achievements are global, all-time
-- data not tied to any open book, so this opens in both Reader view and the
-- File manager. Opens the same list the reading-goal section's "N earned"
-- cell does (views/achievements_view.lua).
function ReadingInsights:onShowReadingAchievements()
    -- Opened straight from the menu (not via the insights popup, which runs
    -- its own background refresh - see ReadingInsightsPopup:
    -- _scheduleAchievementsRefresh() in insights_view.lua). Show the list
    -- immediately with whatever's already on disk: list()/earnedCount() are
    -- cheap, file-only reads (see achievements.lua), so this is instant
    -- regardless of how large the statistics DB is.
    --
    -- The (occasionally expensive, DB-querying) refreshIfChanged() runs
    -- after, in the background, the same "show now, refresh a beat later"
    -- shape the insights popup already uses. In "daily" mode this is a
    -- no-op once per calendar day; in "every_open" it's one cheap
    -- fingerprint query, and only recomputes when the reading data actually
    -- changed. If that recompute unlocks anything, the list - if still open
    -- - is closed and reopened fresh, the same way its own title-bar
    -- long-press reload already does.
    local closed = false
    local widget = AchievementsView.show(function() closed = true end)
    if Achievements then
        UIManager:scheduleIn(0.1, function()
            local ok, changed = pcall(Achievements.refreshIfChanged, ViewSettings.Opt.readAchievementRefresh())
            if ok and changed and not closed then
                UIManager:close(widget)
                AchievementsView.show()
            end
        end)
    end
    return true
end

function ReadingInsights:onShowReadingStatsPopup()
    -- Book-view only: silently ignore if there's no document open (e.g. if
    -- somehow triggered from the file manager).
    if not self:_hasOpenDocument() then return true end
    local popup = StatsPopup:new{ ui = self.ui }
    UIManager:show(popup)
    return true
end

-- Book-view only, like the popups around it: the small Book info popup
-- (cover, title, author, series). Also what tapping the "This book" header
-- of the Book progress popup sends (see book_stats_view.lua).
-- `on_close` (optional, passed along by the Book progress popup) runs when
-- the popup is closed, so that popup can reopen itself.
function ReadingInsights:onShowBookInfoPopup(on_close)
    if not self:_hasOpenDocument() then return true end
    UIManager:show(BookInfo:new{
        ui       = self.ui,
        on_close = type(on_close) == "function" and on_close or nil,
    })
    return true
end

-- Book-view only, same restriction as onShowReadingStatsPopup above: opens
-- the Book progress calendar directly, without going through "This
-- book" first.
function ReadingInsights:onShowBookCalendarPopup()
    if not self:_hasOpenDocument() then return true end
    -- Reuse the same stats-gathering logic as the "This book" popup
    -- (book_stats_view.lua's ReadingStatsPopup:gatherStats) so that
    -- finish_timestamp/started_timestamp get computed here too. Without
    -- this, the calendar opened straight from the menu never learns the
    -- book's estimated finish date, so the forward (›) paging arrow never
    -- appears even when the tap-through path (via "This book") would show
    -- it. gatherStats only reads self.ui, so a plain table works fine.
    local stats = StatsPopup.gatherStats{ ui = self.ui }
    BookCalendar.show{
        ui                = self.ui,
        book_id           = stats.book_id,
        total_pages       = stats.total_pages_for_calendar,
        finish_timestamp  = stats.finish_timestamp,
        started_timestamp = stats.started_timestamp,
    }
    return true
end

-- Adds "Reading insights" under Tools as a submenu.
-- Sub-entries: open the insights popup, open the stats popup (book view
-- only), a separator, then a "Settings" submenu holding the two
-- persistent settings for the insights popup plus the Colors submenu.
-- Everything the menu module needs beyond the plugin instance itself: the
-- views it opens dialogs for, the settings modules its toggles read and
-- write, and the sleep-screen module whose two settings it lists.
function ReadingInsights:_menuDeps()
    return {
        BookCalendar                = BookCalendar,
        About                       = About,
        Colors                      = Colors,
        Fonts                       = Fonts,
        Locale                      = Locale,
        ViewSettings                = ViewSettings,
        SectionOrder                = SectionOrder,
        ChapterBar                  = ChapterBar,
        SkimBar                     = SkimBar,
        SCREENSAVER_TYPE_VALUE      = SCREENSAVER_TYPE_VALUE,
        patchScreensaverMenuBuilder = patchScreensaverMenuBuilder,
        SleepScreen                 = SleepScreen,
    }
end

function ReadingInsights:addToMainMenu(menu_items)
    menu_items.reading_insights_popup = Menu.build(self, self:_menuDeps())
end

return ReadingInsights
