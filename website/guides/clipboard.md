# Clipboard, snippets and emoji

Everything you copied, the text you type often, every emoji and symbol,
and GIFs: typed where you are, in the app you are in.

## Clipboard History

**✦C** at first (its key is yours to change), or `cb` in the launcher,
shows what you copied: text, links,
images, files, and your screenshots too.

![Clipboard History: a color, an email address, a note, an address, a phone number, a command; the color previewed with its Hex, RGB and HSL](images/clipboard.png "Each copy previewed as what it is.")

- **↩** pastes it in the app you were in. **⇧↩** pastes it as plain text,
  **⌘↩** only copies it.
- **Only a part of it?** Drag over the text in the preview, then **⌘C**:
  that part is copied.
- **The text in an image**: **⌘K** on the image → *Show Text in Image*
  puts all its words in the picture's place, to read or pick a part
  from; *Copy Text in Image* (**⇧⌘C**) copies them all, **⇧↩** pastes
  them. A picture copied as a file works the same.
- **Each row says when** it was copied; the line over the list says the
  day.
- **Search** by the words, or a piece of one ("board" finds
  "clipboard"), a bit of a link, or the app it came from ("slack"),
  without worrying about accents, even words inside images. A piece
  needs 3 letters or more: with a shorter word in what you type, words
  are found from their start only. The copy
  found shows the line where your words are. **⇥** searches by meaning, through all the history you
  keep: "my train ticket from yesterday", or what a copy is: "email", "a
  link", "phone number".
  While it searches, the list says so; keep typing to stop it.
- **The preview** beside the list shows each copy as what it is: a link
  as a card (picture, title, site), a color as a swatch with its Hex, RGB
  and HSL, an image with the text in it, a file's thumbnail, code in its
  colors.
- **Pin** (**⌘K** → *Pin*) keeps a copy at the top of the list, under
  "Pinned", for as long as you want: it is not removed when older
  copies are. *Unpin* puts it back at its date.
- **⌘K** also does what the copy is: *Open in Browser* for a link, *New
  Email* for an address, *Open* and *Show in Finder* for a file.
- **One kind at a time**: **⌘K** on a link → *Show Only Links* (on an
  image, *Show Only Images*, and so on), or *Show Only from* the app it
  came from. What you type still searches among them. **⌫** in the empty
  field shows everything again.
- **⌘⌫** forgets one. Changed your mind? **⌘Z** brings it back for 10
  seconds.

Passwords that password managers mark as secret are never kept. Settings
→ Clipboard: how long copies are kept, whether screenshots are kept too,
and the apps whose copies are never kept (*Never keep copies from*).

Two more ways to paste:

- **Paste in Sequence** (✦K V): your last copies, one after the other, a
  key each, newest first. Copy five things, paste them in five places.
- **Paste Latest Screenshot**: your last screenshot, in the app in front.

### Encrypt copies on this Mac

Open **Settings → Clipboard → Advanced** and turn on **Encrypt clipboard
history**. It starts off. While skil.li converts your existing copies,
it pauses recording. Allow enough space for a second copy of the history.

The history, pictures and link previews are encrypted on disk with
AES-256-GCM. The key stays in this Mac’s Keychain. Search and text
recognition still work. Keeping the database in memory uses more RAM
for a long history. You can paste pictures and view them with **⌘Y**.
Dragging a picture offers image data, so apps that need a file may
decline it. Actions that require a picture’s file are hidden.

Encryption covers skil.li’s saved history. The current system clipboard,
original screenshots, earlier backups and what you paste elsewhere have
their own protection. Settings → Privacy shows whether encryption is on.

If the history locks, unlock your keychain and click **Retry** in
Settings → Clipboard. If the key is missing, you need the original key.
If the database has changed, restore it from a matching backup. After an
interrupted conversion, Clipboard and Privacy warn you if a readable
copy remains on disk. Unlock and retry so skil.li can check the encrypted
history and finish removing the readable copy.

A damaged picture or link preview affects only that copy. Restore the
file from a matching backup or select the copy and press **⌘⌫** to
forget it. Turning encryption off requires the key, writes readable files
again and keeps the key for older encrypted copies.

## Snippets

Text you type often (an address, a signature, an IBAN, a reply), saved
once.

1. Type `new snippet` in the launcher, or open Settings → Snippets.
2. Write the text, give it a name and, if you want, a **keyword**
   (`;addr`).
3. Type the keyword anywhere: skil.li replaces it with the text, at once
   or after a space or ↩ (Settings → Snippets → *Expand*).

A snippet can hold placeholders: `{date}` for today, `{clipboard}` for
what you copied, `{cursor}` for where the caret lands. Keywords never
expand in password fields.

**Search Snippets** (`snip` in the launcher) lists them beside a preview
of the snippet as it would type now. ↩ types it, ⌘↩ copies it, and **⇥**
finds one by what you need ("my iban").

**Coming from another app?** Type `import` in the launcher, or open
Settings → Backup → **Import from Raycast or Alfred…**, and choose the
file:

- **Raycast**: Export Settings & Data (`.rayconfig`; snippets, quicklinks
  and clipboard history), or Export Snippets and Export Quicklinks.
- **Alfred**: a snippet collection you exported (`.alfredsnippets`).
- **macOS**: select your rows in System Settings → Keyboard → Text
  Replacements and drag them to the desktop. macOS still expands its own
  after that: remove them there, or both answer.
- **Espanso** (`.yml`) or a table (`.csv`: keyword, text).

You see what comes in, and what stays out and why, before anything is
written. Nothing you have is replaced, and ⌘Z takes the import back.

![Search Snippets: four snippets beside a preview of the selected one](images/snippets.png)

## Emoji and symbols

**⌃⌘Space** at first (it replaces macOS's Emoji & Symbols), or `:` in the
launcher.

- Type a name, in your language or in English. **←→↑↓** move, ↩ types
  it, ⌘↩ copies it.
- **Symbols too**: ⌘ ⌥ ⇧, the Apple logo, « », →, ≠, €, ✓, by their names
  or the words people use ("cmd", "arrow"). Beside a symbol, the keys
  that type it on your keyboard, so next time you need no picker.
- **By feeling**: describe it ("so happy but exhausted"), then ⇥. An
  emoji picked that way comes at once next time for the same words.
- **Skin tone**: Settings → Emoji.

## GIFs

`gif` in the launcher, then a few words: GIFs from Klipy, then the ones
on your Mac whose name has the words. The selected one plays. **↩**
pastes it animated (as a Markdown link in a terminal or code editor),
**⌘↩** copies it, **⇧⌘C** copies its link.

![Search GIFs: a grid of GIFs, the selected one playing](images/gifs.png)
