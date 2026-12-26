# RAW Picker v0.1.0

A lightweight macOS app for culling RAW photos fast, before Lightroom.

## How it works

1. **Open Folder…** (or drop a folder on the window). RAW + JPG pairs are
   grouped, so each shot appears once. All common RAW formats are supported
   (ARW, CR2, CR3, NEF, DNG, RAF, ORF, RW2, …) plus JPG/HEIC/TIF.
2. Navigate with **← →** (also ↑ ↓, Page Up/Down, Home/End), or click the
   filmstrip at the bottom.
3. **Space** selects / deselects (green ✓) and moves to the next photo.
   **X** marks rejected (red ✕). **F** cycles the filter
   (All / Selected / Unselected / Rejected).
4. **Z** (or double-click) zooms to 100% for a focus check; **Z** or **Esc**
   returns to fit. Full resolution is decoded only while zoomed.
5. **Export Selected** (⌘E) copies the selected RAW files — plus same-name
   JPG/XMP sidecars — into a `Selected` folder inside the opened folder.
   Originals are never moved or modified, and files already exported are
   skipped, so exporting twice is safe.

Your marks and position are saved automatically and restored when you reopen
the app. Tick **Subfolders** to include nested folders.

## Why it stays fast

Browsing never decodes the full RAW. Previews come from the JPEG embedded in
the RAW file, downscaled to screen size, cached, with neighbours preloaded.
Thumbnails are tiny and loaded lazily. The heavy full-resolution decode
happens only when you zoom.

## Install

Unzip, drag **RAW Picker.app** to Applications. The app is not notarized
(personal build), so the first launch needs **right-click → Open**, then
confirm **Open**. After that it launches normally.

Requires Apple Silicon and macOS 13 or later.
