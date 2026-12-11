# Changelog

## v2.13.2 (2026-12-11)

* **Fixed: tapping some ☁ Tamil books failed with "cannot write … Invalid argument".** The on-device
  catalog still held file names that older versions had cut in the middle of a letter. Download paths
  now drop any half letter, so these books download without waiting for a full sync.
* **Fixed: a few ☁ books with long titles were missing from KOReader collections.** When a placeholder's
  name changed (as it did for long Tamil titles in v2.13.1), cleaning up the old one also deleted the new
  one. The book's folder is now kept.

## v2.13.1 (2026-12-11)

* **Fixed: KOReader crashed when updating KOReader collections from the Library** (with collections set
  to shelves or both). A ☁ placeholder that could not be written was handed to KOReader's collections,
  which crash on a file that is not there. Such an entry is now skipped (and noted in the debug log)
  and tried again at the next update.
* **KOReader collections now mirror only the Library's own shelves** (lists, collections, your folders).
  Series are no longer turned into collections. The setting is now simply on or off. If it was set to
  "series" or "shelves and series", it becomes on, and the series collections the plugin made earlier are
  removed shortly after KOReader starts. Books you added to them yourself are kept.
* **Fixed: long Tamil (and other non-Latin) titles made file names the Kindle refuses.** Names longer than
  120 bytes were cut in the middle of a letter. They are now cut between whole letters, so those books'
  placeholders and downloads get valid names.

## v2.13 (2026-12-10)

Library management from the web and the device. Most of this needs a Library update (described in the
project's prompt for the Library). Until the Library has it, each part is skipped quietly and
everything works as before.

* **Send to Kindle / Remove from Kindle on the web** *(needs the Library update)*: each sync registers
  this device on the Library's Devices page, downloads the books sent to it (browse-only ones too), and
  removes the ones you removed there. The sync summary lists them.
* **Change feed** *(needs the Library update)*: a quick sync asks what changed since the last sync. When
  books were removed, moved out of a folder or replaced, it does a full sync instead, so those changes
  arrive right away instead of at the weekly full sync.
* **Shelves from the device**: long-press a book, then **Shelves…**, to tick or untick your lists and
  collections on the Library, or make a new list. The catalog and KOReader collections follow.
  *(The Library must mark which shelves you can edit; until then the dialog says it can't.)*
* **Per-device settings on the web** *(needs the Library update)*: folder rules and formats set for this
  device on the Library go over the ones set here. *Folders to sync* shows them as "Library". Turn off
  *Settings ▸ Library features ▸ Use settings from the Library* to ignore them.
* **Exact reading position**: places sent to the Library include the exact spot (EPUB), the page and the
  device. When the Library sends them back *(needs the Library update)*, the jump goes to that exact
  spot, and the question names the device.
* **Cleaner data**: the Library's own book titles and folder ids, kinds and counts are used when it sends
  them *(Library update)*. Otherwise the plugin tidies titles and reads the folder text as before.
* **On hold and reviews go to the Library**. A Library that refuses On hold gets the rest, and On hold
  stays on the device. **Reading stats** are sent at each sync to a Library that keeps them *(Library
  update)*; *Library features ▸ Send reading stats to the Library* turns this off.
* **Wishes from accounts that are not admins** go to the Library for an admin to approve *(Library
  update)*, instead of waiting on the device.
* *Test connection* lists the new Library features as "not on this Library yet" instead of counting
  them as missing.

## v2.12 (2026-12-10)

* **Downloads you tap run in the background.** Tapping a ☁ book (in the Library list or in a
  collection), or *Download now*, no longer holds the screen until the book is here. You can keep
  browsing or reading; the book shows ⬇ while it downloads and opens when it arrives. If you are reading
  another book by then, it asks first. Tap it again to see how far it got, or to stop it (what arrived
  is kept, and the next tap continues from there). A second book tapped meanwhile waits its turn.
* **Faster full syncs.** A full sync used to read every Library folder page by page and then the whole
  catalog again. Now it reads the catalog first and works out each folder's books from it. A folder is
  read on its own only when its book count doesn't match what the catalog says. When the Library tags
  every book with all of its folders, no folder needs reading at all.
* **Weekly full sync with *Sync automatically: when Wi-Fi connects*.** Quick syncs don't see books
  removed from the Library, or moved between folders without any folder's count changing. Now a full
  sync runs instead when the last one is a week old.
* **Covers on ☁ placeholders.** Syncs fetch the Library cover of each browse-only book in a mirrored
  collection (once per cover, at most 60 per sync, only with *Keep covers and book info up to date* on),
  and the placeholder shows it in KOReader's and ZenOS's collections. A removed placeholder no longer
  leaves its folder behind.

## v2.11.1 (2026-12-10)

* Safer ☁ placeholders: if a placeholder ever opens as a page (a way of opening books the plugin does
  not catch), it is closed right away, taken out of History, and you get the usual **Download?**
  question. Placeholders are also recognised when KOReader hands over the storage's real path.
* Quicker answer when the Library server cannot be reached: server search, page count and cover give
  up after about 8 seconds (they waited 30 before), and the message says what failed (address not
  found, no answer, connection refused, secure connection) instead of a raw error.
* Faster lists and taps: the sync state is kept in memory and only read again when it changes. Library
  folders, taps, long-presses, book open and close no longer read it from storage each time. A book's
  details read the descriptions file once, not on every tap.
* Lighter collections update: nothing is written when nothing changed, each book file is checked once
  (also when it is in several shelves), the update is skipped after the small sync that runs when a book
  closes, and a downloaded ☁ book opens first, with its collection fixed a few seconds later.
* Fewer writes while reading: your place and reading stats are kept in memory and written when the book
  closes, the device sleeps, a sync starts, or every 10 minutes (every minute before).

## v2.11 (2026-12-10)

* New: **browse-only (☁) books show in the mirrored KOReader collections.** A collection made from
  Telegram books used to look empty on the device, because KOReader collections only held downloaded
  books. Now each browse-only book that is not downloaded is in its collection as a ☁ placeholder (title
  and author, "☁" in the name).
* Tap a placeholder: it asks **Download “name”?** (size, pages, any Wi-Fi or battery note), downloads the
  book (continuing a stopped download) and opens it. The downloaded book takes the placeholder's place in
  the collection. This works from KOReader's Collections and from ZenOS's Collections tab, also while a
  book is open.
* Long-press a downloaded browse-only book: **Remove download (keep ☁)** deletes the file and puts the ☁
  placeholder back. Long-press a placeholder: **☁ Download from the Library**.
* *Browse only ▸ Files from Telegram channels* is unchanged: switch it off and those books sync as
  normal books, in the same place in the collection.
* How: KOReader drops collection entries whose file is missing, so a placeholder is a tiny page in
  `koreader/settings/librarysync-cloud/` (outside your Library folders, so the file browser never shows
  it). On newer ZenOS the placeholders are also a ZenOS book source, so opening one never marks it as
  being read.

## v2.10.1 (2026-12-10)

* Fixed: a **collection made in the Library web app did not show up** in KOReader's collections until a
  full sync. Quick syncs (and *Sync automatically: when Wi-Fi connects*) only asked for new books, and the
  books in a new collection are usually not new. Now every quick sync also reads the folder list (one
  small request): a collection, list or folder that is new, or whose book count changed, is read again, its
  books are downloaded, and the KOReader collection is made or updated. Collections deleted in the web app
  are taken out of the catalog too.

## v2.10 (2026-12-07)

Browse-only (☁) books, such as Telegram PDFs, now work in a simpler way:

* In a folder they show **just their name** (and ☁). The size is no longer shown in the list; it is shown
  when you tap the book.
* Tap one and it asks **Download “name”?** with the size, page count and any Wi-Fi or battery note. Nothing
  is fetched until you choose **Download**. The book then opens.
* Tap a browse-only book that is already downloaded and choose **Open** or **Remove from this device**.
  Removing deletes the file, and the book goes back to just its name in the list. It is still browse only,
  and your reading data is kept. Tap it again to download it again.
* Other settings are unchanged: Remove after finishing and Keep downloaded stay off unless you turn them on.

## v2.9.1 (2026-12-07)

* Fixed: **folders slow to open and the device hanging** in the file browser after a sync. When a sync
  updated covers and book info, it dropped those books from the cover browser's memory, so the file browser
  (and ZenOS's Library) had to open every one of them again, up to 100 books per sync. Now new titles,
  authors and series are written straight into the cover browser's entry; only a book whose cover changed is
  read again. Books whose info on the device is already the same are left alone.
* Faster: those cover browser updates go in one database transaction, so finishing a sync no longer
  stalls the screen while hundreds of small writes reach the flash storage.
* Faster: the Library view keeps the catalog in memory and reads it again only when a sync changed it,
  instead of reading the whole file for every list you open.
* Faster: checking whether a book is on the device uses a file-system lookup instead of opening the file.

## v2.9 (2026-12-05)

Browse-only (☁) books, mostly PDFs and Telegram files, get eight improvements:

* New: **Telegram groups** in the Library: each group or channel the Library's files came from, with its
  books (newest first), **Search in this group…** and **Only books not on this device**. Search also finds
  a group by name. Long-press shows *From: Telegram group @name*.
* New: **download ahead.** Select several books ▸ **Download now (N not on the device, size)** fetches them
  one after another, with one question for the lot. The cache limit and storage guard never remove a book
  from the same batch.
* New: **Remove after finishing** (*off*, *1 day*, *1 week*): a browse-only book you finished is deleted
  from the device after that long. It stays in the list with ☁, keeps your reading data, and is listed
  under *Removed books* (marked *browse only, finished*) so you can bring it back.
* New: **Keep downloaded: the last 5, 10, 20 or 50** browse-only books (default *all*). The oldest go
  first, but never one that is open, kept offline or on Read later. When a download needs room (*Keep free
  at least*, *Storage budget*), browse-only books go before anything else. Each is listed under *Removed
  books* (*browse-only cache*).
* New: **tidier titles.** Messy file names show as titles: *The_Martian_final (2).pdf* becomes *The
  Martian*. The original name is still in the details. *Tidy messy file names* switches it off. Long-press ▸
  **Cover** shows the cover the Library has for the book.
* New: **ask before a download** when the file is big (*Big books: over N MB*) and the device is not on a
  trusted Wi-Fi network (a phone hotspot or mobile data counts), or when the battery is below the battery
  rule. *Ask before a download*: *not on trusted Wi-Fi, or low battery* (default), *always for big files*,
  or *never*.
* New: **continue a failed download.** If a download stops part way, *Try again* continues from where it
  stopped instead of starting over. The list shows how far it got (*☁ ◐40% 12.0 MB*), and tapping the book
  offers *Continue download and open · 4.8 of 12.0 MB*.
* New: **pages before you download.** The tap dialog and details show the page count when the Library has
  one. Long-press ▸ **Page count** asks the Library for it. Library **v1.58.0** counts PDF pages (Telegram
  files too, without downloading them) and sends each file's pages and Telegram group. With an older
  Library, details show the size only and say the page count is not known.

## v2.8 (2026-12-05)

* New: **browse only, download when opened.** PDFs (by default) and files the Library got from Telegram
  channels or groups stay in the Library list with **☁ and their size**, and no sync downloads them (full,
  quick, background, Wi-Fi retry, the preview and its estimate leave them out). Tap one ▸ **Download and
  open** fetches just that file and opens it. Long-press a downloaded one ▸ **Remove download** frees the
  space; the book stays in the list with your reading data. Books already on the device stay.
* New: **Settings ▸ Browse only: download when opened**: which formats are browse only (PDF ticked; also CBZ,
  EPUB, KEPUB, AZW3, MOBI), *Files from Telegram channels* (on), browse-only folders, the books you set by
  hand, and how many browse-only books are not on the device (and their size).
* New: long-press a book ▸ **Browse only** (or **Sync this one** for one PDF you want with every sync).
  The details say why a book is browse only and where it came from.
* Change: the folder rule *Off* is now called **Browse only** (same behaviour). The sync log counts the
  browse-only books not on the device. *Read later*, *Keep offline*, *Next in series* and *Download
  everything in this folder* still fetch browse-only books, because you asked for those.
* Needs Library **v1.56.1** for the Telegram switch (it adds `library:source` to each file link); the format
  switches work with any Library.

## v2.7 (2026-11-25)

* New: **downloads continue where they stopped.** A download cut off by flaky Wi-Fi is retried up to 4 times
  in the same sync, each try continuing from what was already saved (HTTP `Range`) instead of starting
  again; what is still missing waits for the next sync. A partial file is only continued for the same file
  (a changed copy on the server, or a wrong piece, starts it again), and a partial file that is already
  whole is just moved into place. Joined in small chunks, so a big book no longer sits in memory at once.
* New: **progress conflicts.** When this device and another one both moved a book's place since the last
  sync, the sync sends neither and lists the book under **Library ▸ Progress conflicts** with both places;
  pick this device's place or the Library's (also asked when you open the book).
* New: **Keep offline.** Pin a book (long-press in the Library, *Library: this book* while reading, or a bulk
  action): cleanup, the sync preview's removals, the storage budget and *Remove finished books* never remove
  it. **Kept offline** lists them.
* New: **reading time left** in the Library lists, the book details and *Library: this book*, from your own
  reading speed (on-device stats) and the book's pages.
* New: **wishlist.** Add books the Library does not have (*Title by Author*, also offline, or from a server
  search that found nothing). The next sync adds them to the Library's Auto download list *From KOReader*
  and asks it to search; once a book is in the Library, the sync brings it to the device. Needs an admin
  account; otherwise, or on a server without Auto download, the wishes wait on the device.
* New: **update notice.** Once a day after a sync, the plugin checks GitHub for a newer release and shows
  **Update available** with what changed. *Check for updates now* asks right away.
* Polish: the Library server's 502/503/504 answers (a busy or waking server) are retried; a plain 500 is not.
  Resumed bytes no longer inflate the measured download speed (used for the time estimates). *Save debug log*
  lists the plugin's state and the last sync's failures; the plugin log names failed books. The health check
  says whether the server takes wishlist books. Release notes now come from this changelog (they are what the
  update notice shows). Every list stays named for ZenOS; the UI test now fails on any unnamed full-screen list.

## v2.6 (2026-11-23)

* Fixed: a second page bar ("2 / 2" under the list's own) and a shorter list in Library sync settings and
  the plugin's other lists on ZenOS. ZenOS takes any unnamed full-screen list for its Collections view and
  makes it shorter to leave room for its tab bar, so the file browser's page bar showed underneath. The
  plugin's lists now have their own names. Settings also get one clean (flashing) refresh when they open,
  so text from the screen before does not ghost through.
* New: sync progress. **Sync status** opens a window with books done and still to go, MB downloaded of the
  total, the book being downloaded, speed and time left. It updates every 4 seconds (only the text box,
  gentle on e-ink), opens by itself when you start a sync (setting **Show progress when a sync starts**),
  has **Stop sync** and **Hide**, and works for background syncs. New gesture action *Library sync: show
  sync status*. The on-screen sync (background off) shows the same details.
* New: before a sync you start downloads anything, it shows how many books it will download, their total
  size and about how long it will take, with **Start** and **Cancel**. The time comes from the speed
  measured in your earlier syncs (a rough guess until the first one). The sync preview shows the time too.
  Setting **Ask before downloading (books, size, time)**, on by default; automatic syncs never ask.
* The end-of-sync summary now gives the size downloaded, how long it took and the average speed.

## v2.5.3 (2026-11-23)

* Fixed: every `https://` server address failed ("not connecting"). The plugin asked LuaSec to follow
  redirects, which LuaSec refuses outright ("redirect not supported"). Requests now go through KOReader's
  LuaSocket, which handles https and redirects, with LuaSec (no redirects) only as a fallback.
* Test connection now says which step failed: name lookup, secure connection, time-out, refused, no
  network, or a redirect it could not follow, plus the raw error.

## v2.5.2 (2026-11-23)

* Fixed: KOReader crashed on start (and on *Test connection*, *Sync now* and other actions) with
  "attempt to call method 'path' (a string value)". KOReader's plugin loader sets `path` (the plugin's
  folder) on every plugin, which replaced the plugin's own `path()` helper. The helper is now `dataPath()`.
  The UI test now sets `path` the way KOReader does, so this cannot come back unnoticed.

## v2.5.1 (2026-11-23)

* Fixed: *Test connection* could crash KOReader (seen on ZenOS). Its "Checking…" message was closed
  twice (it had a zero timeout and was closed again by hand), the network check ran on KOReader's own
  thread, and parts of the result screen were not protected. The check now runs in a background process
  with a 2-minute limit, the message is closed once, and every step is guarded.
* New: *Save debug log* (Library sync settings) writes `librarysync-debug.txt` to the Library folder with
  the plugin's log, the end of KOReader's crash.log, the version and the settings (passwords and tokens
  hidden), and shows the path. The plugin now keeps a log file as it goes, so it survives a crash.

## v2.5 (2026-11-23)

* Reading goals: books to finish this year and each month, with a progress line at the top of the Library.
* Battery and charger rules for automatic syncs: only while charging, and/or not below a battery level
  (default 20 %). Override switch *Ignore battery and charger rules (sync anyway)*. *Sync now* always runs.
* Bandwidth-friendly mode: covers and book info first, then books smallest first; optionally big books only
  on trusted Wi-Fi networks.
* Find duplicates on this device (two folders or two formats) and keep one; the others are not downloaded again.
* New on this device: what recent syncs brought in, newest first, one tap to open.
* Test connection is now a health check: reachability, sign-in, catalog, account, server version and the
  features this server supports or lacks, in plain words.
* Reading stats: pages and reading time per day and per week, kept on the device (the Library has no
  endpoint for them).
* Select several books in the Library: mark as finished, move to a folder, remove from the device, or
  put on Read later.

## v2.4 (2026-11-22)

* Did not finish and ratings sent to the Library (`PUT /api/downloads/<id>/status`), and read back from the catalog.

## v2.3 (2026-11-22)

* Reading status both ways, ratings, highlights and notes, push on book close, storage budget and
  auto-remove with undo, format per folder, covers and book info, next in series.

## v2.2 (2026-11-22)

* Two-way progress, server search, per-folder rules, sync preview, Wi-Fi retry and resume, sync log,
  shelves and series as KOReader collections, read later.

## v2.1 (2026-11-21)

* Offline browsing, background and automatic sync, folders to sync, cleanup, reading progress.

## v2.0 (2026-11-21)

* The plugin became librarysync.koplugin, an OPDS sync client for the Library server.
