# Import from Raycast, Alfred and the others

**Status**: built 2026-12-31 (issue #166), covered by unit tests and
`selftest imports`; not tried yet on real exports by the maintainer. It
replaces the Raycast imports hidden since 2026-10-15.

Someone who comes from another launcher has years of snippets there.
Typing them again is the reason not to change. One file, exported by the
other app, brings them in; what does not fit is said by name.

## Moment

1. **When.**
   - The first days with skil.li, once, with the other app still
     installed: its export is made there, then opened here.
   - Later, a colleague's Alfred collection or a team's table of replies.
2. **The path.** Settings → Backup → **Import from Raycast or Alfred…**,
   or the same words in the launcher ("import", "raycast", "alfred",
   "migration"), or the link `skilli://run/cmd:importFromApps`. Choose
   the file, type its passphrase if it has one, read what comes in,
   Import. The welcome's last step has the same words, in small, beside
   Start: it ends the welcome and opens the same sheet. No step of its
   own: most people have nothing to bring.
3. **Hint or push.** Neither. The strip at the bottom of the pane says
   what came in, with Undo, since most of it is out of sight.
4. **Deterministic or AI.** All code: the same file and the same skil.li
   give the same plan (`ImportPlan`). Nothing leaves the Mac, no picture
   that came in is shown to Jev by itself.
5. **Wrong.** What is about to be written is shown before. Nothing the
   user has is changed or replaced. ⌘Z for 10 s takes the whole import
   back; after that, Undo beside Last import does, until skil.li quits
   or another import. Both leave what was changed or used since (below).

## What is read

Told by the file's bytes; its name counts only for plain text and for
Raycast 1's encryption, which has no mark of its own.

| From | File | What comes in |
| --- | --- | --- |
| Raycast 2 | `.rayconfig`, encrypted or not | Snippets, quicklinks, clipboard history (text, links, PNG pictures, pins, dates, the words it read in pictures) |
| Raycast 1 | `.rayconfig` not encrypted; JSON of Export Snippets and Export Quicklinks | Snippets, quicklinks |
| Alfred | `.alfredsnippets` | Snippets, with the collection's prefix and suffix around each keyword |
| macOS | `.plist` dragged out of System Settings → Keyboard → Text Replacements | Snippets |
| Espanso | `.yml` match files | Plain matches (`trigger` or `triggers`, `replace`), `$|$` as `{cursor}` |
| A table | `.csv`, `.tsv` | Columns named name, keyword, text; or, without names, keyword and text, or name, keyword and text |

`.rayconfig` as Raycast 2 writes it: `RAYCFG3\n`, the header's length
(4 bytes, little-endian), the header (JSON, gzipped), the body (JSON,
gzipped, then encrypted), GCM's 16-byte tag. Its first exports were JSON
around a body in hexadecimal; both are read. The key is
scrypt(passphrase, salt, N 16384, r 8, p 1), 32 bytes, for AES-256-GCM
with an IV of 12 or 16 bytes. The formats were written down from what
public readers of these files document; no code of theirs is here.

Raycast 1's encrypted files (AES-CBC, nothing that proves the file was
not changed) are refused, and the sheet says what to do: Export Snippets
and Export Quicklinks.

## Limits

- 8 MB for the file, 16 MB for all it unpacks to, counted as it unpacks
  and not as the file says; 10,000 entries.
- What the reader makes of a file counts too, before it is made
  (`ImportBudget`, 16 MB of text): a long prefix that Alfred puts around
  each of 10,000 keywords, a text that Espanso gives to each of its
  triggers. A table has 1,000 columns at most.
- The gzip and zip readers are skil.li's own over Apple's Compression: no
  tool is run, nothing is written on disk, checksums are checked. A zip
  with an absolute path, `..`, a backslash, a symbolic link, encryption
  or zip64 is refused whole, and so is one whose two descriptions of a
  file (its own header and the list at the end) do not agree.
- The passphrase is used once and kept nowhere; the key and what derives
  it are zeroed. The field's own string is let go, which Swift does not
  promise to zero.
- A picture the export names is read only in Raycast's own folder,
  `~/Library/Application Support/com.raycast.macos` (`ImportPicture`), at
  most 40 MB. The path is opened as it was checked, with
  `O_NOFOLLOW_ANY`: a link anywhere in it is refused by macOS itself, so
  nothing can lead elsewhere between the check and the read. No other
  folder is on the list, a Mac app's container least of all: macOS would
  ask the user, in skil.li's name.

## What stays out, and why it is said

- **Snippets**: already here (same name and text, or same keyword and
  text), a keyword another snippet has, one with a space, of one
  character or over 40, no text, control characters, what Espanso does
  and skil.li does not (variables, forms, regexes, images).
- **Quicklinks**: already here (same address), not `http(s)`, a
  placeholder a quicklink does not fill (`{clipboard}`…).
- **Copies**: already here, copied files, pictures gone or not PNG, keys
  and tokens and copies too old when Settings → Clipboard says so, all of
  them when the history is off.

Kept, with a line to know it: a placeholder a snippet does not fill
(typed as written), a snippet Alfred did not expand by itself (without
its keyword, or skil.li would), a name another snippet has.

## Written in one go

`ImportWriter`. Copies in one SQLite transaction, then the snippets'
files (each written under another name, then given its own, never over one
that is there), then the quicklinks. What fails takes back what was
written before it. It is not one transaction across the three: skil.li
killed in the middle leaves the parts already written, and the same file
imported again adds only the rest.

Should taking back fail too (a folder that turned read-only), the sheet
says what is still there and why, never "Nothing was imported", and what
is left becomes the Last import: its Undo tries again.

## Undo

Gone: what the import brought and nobody touched. Kept, and counted in
the line beside the button (⌘Z says it at the bottom of the screen when
the pane is not in front):

- a snippet or a quicklink changed since, typed, copied or opened since,
  or that has a shortcut, an alias or a pin now. None of these is
  removed;
- a copy copied again, pinned or unpinned since.

A copy carries the import that brought it (`items.import_batch`, never
given twice). Its row's id is not enough: SQLite gives the id of a deleted
row to a later one, and undo must never delete what the user copied.

A file that cannot be read or removed is not taken for gone nor for kept:
the line says why, and Undo tries again with what is left.

## Not in it

- No agent tool: an agent has no business with a passphrase, and the
  review is the user's.
- No button in Snippets or Quicklinks: one place, found by the settings
  search and the launcher.
- Raycast's aliases, hotkeys, notes and extensions; Alfred's workflows.
