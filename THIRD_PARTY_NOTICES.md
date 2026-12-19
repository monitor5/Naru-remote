# Third-Party Notices

Naru includes the open-source components below. Their licences apply to those components
only. The full licence texts ship with the app in `Naru.app/Contents/Resources/Licenses/`
and are in the `LICENSES/` folder of the source tree; the app shows this file under
**Naru ▸ Third-Party Notices…**.

| Component | Version | Licence | How it is included | Full text |
|---|---|---|---|---|
| FreeRDP (with WinPR) | 3.34.2 + patches | Apache-2.0 | statically linked, modified | `FreeRDP-Apache-2.0.txt` |
| OpenSSL | 3.6.5 | Apache-2.0 | statically linked, unmodified | `OpenSSL-Apache-2.0.txt` |
| json-c | 0.19 | MIT | statically linked, unmodified | `json-c-MIT.txt` |
| dav1d | 1.5.5 | BSD-2-Clause | statically linked, unmodified | `dav1d-BSD-2-Clause.txt` |
| libusb | 1.0.30 | LGPL-2.1-or-later | separate dynamic library, unmodified | `libusb-LGPL-2.1.txt` |

## FreeRDP 3.34.2 (including WinPR)

- Source: https://github.com/FreeRDP/FreeRDP (tag `3.34.2`)
- Licence: Apache License, Version 2.0 — https://www.apache.org/licenses/LICENSE-2.0
- Copyright © the FreeRDP authors and contributors.
- Modifications (Apache-2.0 §4b): Naru's engine is **not** the unmodified FreeRDP. It is built
  from the tag plus the patches in `patches/` of the Naru source tree; `patches/README.md`
  lists them and each patch file states what it changes. FreeRDP ships no `NOTICE` file. Parts of `Sources/NaruEngine` are
  adapted from FreeRDP's `client/Sample`, `client/SDL` and `client/common` (Apache-2.0).

## OpenSSL 3.6.5

- Source: https://www.openssl.org/
- Licence: Apache License, Version 2.0
- Copyright © The OpenSSL Project Authors.

## json-c

- Source: https://github.com/json-c/json-c (tag `json-c-0.19-20260627`)
- Licence: MIT
- Copyright © 2009-2012 Eric Haszlakiewicz; Copyright © 2004, 2005 Metaparadigm Pte Ltd.

## libusb 1.0.30 (USB device redirection) — dynamically loaded, not statically linked

- Shipped as the separate file `Naru.app/Contents/Frameworks/libusb-1.0.0.dylib`, built from the
  unmodified release https://github.com/libusb/libusb/releases/tag/v1.0.30
  (`libusb-1.0.30.tar.bz2`, SHA-256 `fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf`)
  by `scripts/build-deps.sh`. Naru loads it only when a connection redirects USB devices.
- Licence: GNU Lesser General Public License, version 2.1 or later —
  https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html (full text in the libusb source,
  file `COPYING`).
- Copyright © 2001 Johannes Erdfelt, © 2007-2009 Daniel Drake, © 2010-2012 Peter Stuge,
  © 2008-2016 Nathan Hjelm, © 2009-2013 Pete Batard, © 2009-2013 Ludovic Rousseau,
  © 2010-2012 Michael Plante, © 2011-2013 Hans de Goede, © 2012-2013 Martin Pieuchot,
  © 2012-2013 Toby Gray, © 2013-2018 Chris Dickens, and the other libusb authors.
- You may replace this file with your own build of libusb 1.0 (same file name, arm64,
  re-sign the app ad hoc afterwards: `codesign --force --sign - Naru.app`). The corresponding
  source is the release above; on request the Naru project provides it as well.

## dav1d 1.5.5 (AV1 decoding)

- Source: https://code.videolan.org/videolan/dav1d (release `1.5.5`, tarball pinned by SHA-256 in
  `scripts/build-deps.sh`), unmodified.
- Licence: BSD 2-Clause
- Copyright © 2018-2025, VideoLAN and dav1d authors. All rights reserved.
- Used only when a server offers AV1 and the Mac has no hardware AV1 decoder for the stream.

## Video decoding

H.264 and HEVC streams (and AV1 where the Mac supports it) are decoded by Apple's
VideoToolbox framework, which is part of macOS. The only video decoder Naru bundles is
dav1d (above). Frame interpolation uses VideoToolbox as well.

## Trademarks

Naru is an independent project. It is not affiliated with, endorsed by or sponsored by
Microsoft. "Windows" and "Remote Desktop" are trademarks of the Microsoft group of
companies and are used only to describe compatibility.
