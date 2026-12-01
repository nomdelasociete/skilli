# Meetings

Your next meeting one key away, a nudge before it starts, and, when you
want it, a recording written out on your Mac.

## Your calendar

skil.li reads the calendars of your Mac (System Settings → Internet
Accounts: Google, iCloud, Exchange…). The first time, macOS asks to let
it.

- **In the menu bar**: the next meeting, "in 12 min" before it, a red
  camera when it started and you have not joined, "20 min left" during
  it.
- **In the launcher**: in the minutes before a meeting, it is the first
  row before you type. ↩ joins the call.
- **`cal` in the launcher**: your coming events. ↩ joins, ⌘⌫ deletes one
  (⌘Z brings it back; one with invitees asks first).
- **Add an event** in your words: `event lunch with Margot tomorrow 1pm`,
  or ask "block two hours for focus on Thursday morning".
- **Copy Availability**: your free time in the next five working days,
  ready to paste in a mail.

## Before it starts

A card comes up before a meeting (or the screen dims, as you choose in
Settings → Calendar → *Alerts*): its title, who is in it, and:

![The card before a meeting: Weekly design review, Google Meet, Margot and Camille, with Join ↩ and Record ⌘R](images/meeting-card.png)

| Key | Does |
| --- | --- |
| ↩ | Join the call |
| ⇥ | Check Camera & Mic: your camera live and your microphone's level |
| ⌘R | Record it, then join |
| ⌘↩ | Open the event in your calendar |
| esc | Dismiss |

No card once you are already in the call, and a card still up goes away
as you join.

## Record a meeting

Click the input name or chevron beside **Microphone** in the Record
card to choose an input. During a recording, open the red-dot menu and
choose an input under **Microphone**. Switching keeps the same recording
running. **System Default** follows the input selected in macOS Sound
settings. Picking a named device affects only skil.li's recorder.

The recorder takes your microphone and your Mac's sound (the other side
of the call), as two tracks, and writes them out on your Mac when you
stop. Recording and transcription happen on your Mac.

**Start it** with **⌘R** where the meeting already shows: its card, its
row in the launcher, or its menu in the menu bar once you are in the
call. Or type `rec` in the launcher (`rec Weekly sync` to name it). It
never starts by itself, and the first time it reminds you that the
others must agree to be recorded.

When several people share one microphone, check **Multiple people on this
microphone** in the Record card. In-person meetings detected from the calendar
start with this on. It also works with the Mac’s sound on for remote
participants. The transcript labels room voices **Speaker 1**, **Speaker 2**,
and so on. Click a speaker’s name to identify them.

To repair an existing recording, open **⌘K → Transcribe Again…** and choose
the same checkbox. Review the speakers before sharing. If your publishing
skillie syncs transcript edits, it updates the same meeting. You can also
run it again from ⌘K.

**While it records**, a red dot in the menu bar shows the time and both
sides' sound. Its menu pauses, resumes, stops, or turns a source off.
When the call app leaves the call, or the meeting is over and quiet for a
minute, a card offers to stop. If a side records nothing (your headset's
microphone giving no sound at all, for example), an orange mark shows in
the menu bar within seconds, and a card offers **Start Again**.

**Webcam and screen** are off until you turn them on, from the card or
the red dot's menu: the meeting's window is recorded with the sound, and
the text on the slides is read and kept with its time. To show more than
one window, pick **Whole Screen** in the Screen row's list: everything on
that screen is recorded, notifications and other apps too (skil.li's own
windows are left out), and the card says so.

![The Record card's Screen list: the meeting's window, the whole screen of each screen by its name, then the other windows](images/recorder-screen.png "With several screens, the one the meeting is on comes first.")

## After the meeting

The recording opens in its own window: both sides' waveforms, and the
transcript line by line, **Me** and **Them** (each voice on its own lines:
Them 1, Them 2…, until you name them).

![A recording's window: both sides' waveforms above the transcript, each line with its speaker and time](images/recorder-window.png "Click a line to play from there.")

- **In the Dock**: while the window is open, skil.li is in the Dock and
  in ⌘⇥, its dot a red recording light. Click it to come back to the
  window.
- **Click a line** to play from there.
- **Name a speaker**: click the name (or ⌥↩), then pick from the invitees.
  The Rename menu checks the linked calendar occurrence even on older recordings.
  For Google Workspace groups, connect **Google Groups in Recordings** in
  **Settings → Calendar**. Enter your Workspace domain and sign in to Google
  with an account that can view the group's members. If your build asks for an
  OAuth client file, use a Google Cloud **Desktop app** client from a project
  with the **Cloud Identity API** enabled. skil.li looks up direct group members
  when a linked recording starts and saves them with it. An older recording
  without a saved guest list can suggest the group's current members.
  If your account can't read the group, copy the expanded guest list from your
  calendar and paste it into **Import Invitees…**. **Save** adds the names to
  the recording's Rename menu immediately.
- **Fix a line**: select it, ↩ edits its words, ⇥ gives it to the next
  speaker, ⌘⌫ deletes it. ⌘Z undoes.
- **⌘K** for more, sent to your SI only when you pick it, and only the
  words: **Summary**, **Chapters**, **Action Items to Reminders** (each
  linked back to when it was said), **Recap Mail to the Attendees** (a
  draft in your mail app; you send it), **Ask About This Meeting**
  ("what did we decide about the launch date?"), answered from the
  transcript with who said it and when. A recording's row in `recs` has
  Ask in its ⌘K too.
- **Your skillies for recordings** are in the same ⌘K: one runs on this
  recording's folder (its sound, pictures and transcript), its card
  showing how it went. The one picked to run after each transcript is
  said in the window: when it ran, and its last line.

![The Import Invitees dialog in a recording](images/recorder-import-invitees.png "Paste the copied guest list, or enter one name per line.")

![A recording's ⌘K: Summary, Chapters, Action Items to Reminders, Recap Mail to the Attendees and Ask About This Meeting by Claude, then Transcribe Again, Rename, Show in Finder, Copy Transcript and Delete Recording](images/recorder-actions.png "Your SI's actions first, sent only when you pick one.")

**Better transcription**: Settings → Recorder offers a 1.6 GB download
(whisper large-v3-turbo) that runs on your Mac: about 40% fewer errors
than macOS's own engine, and it knows the attendees' names.

**Find it later**: `recs` in the launcher searches recordings by title,
date, attendees, and the words said. **Rename…** in a recording's ⌘K (or
on its row in `recs`) renames it and its folder. **Import Recording**
(`import`, or drop a file on a recording's window) turns a voice memo or
another app's recording into one; while a meeting records, its
transcript waits for that meeting's.

**A transcript that could not be made** says why in its window, with the
engine and the language to try, then Transcribe ↩. macOS's engine also
covers the languages of macOS's dictation (Dutch, Polish, Swedish…).

## Settings

- **Settings → Calendar**: what the menu bar shows, alerts (with *Try*),
  where events and Google Meet open, calendars to leave out.
- **Settings → Recorder**: microphone, the Mac's sound, webcam, screen,
  language, engine, where recordings are kept and when they are deleted.
  *After each transcript* is off until you pick a skillie there: it then
  gets every recording from now on, once its transcript is written (⌘Z
  takes it back). **Open recording window** chooses whether the window opens
  when the transcript is ready or after the skillie finishes.
