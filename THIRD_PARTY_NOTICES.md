# Third-Party Notices

Naru statically links the following open-source components. Their licences apply to
those components only.

## FreeRDP 3.34.2 (including WinPR)

- Source: https://github.com/FreeRDP/FreeRDP (tag `3.34.2`)
- Licence: Apache License, Version 2.0 — https://www.apache.org/licenses/LICENSE-2.0
- Copyright © the FreeRDP authors and contributors.
- Modifications: built from the unmodified tag plus the patches in `patches/` of the Naru
  source tree (each patch file states what it changes). Parts of `Sources/NaruRDP` are
  adapted from FreeRDP's `client/Sample`, `client/SDL` and `client/common` (Apache-2.0).

## OpenSSL 3.x

- Source: https://www.openssl.org/
- Licence: Apache License, Version 2.0
- Copyright © The OpenSSL Project Authors.

## json-c

- Source: https://github.com/json-c/json-c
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

## Video decoding

H.264 and HEVC streams are decoded by Apple's VideoToolbox framework, which is part of
macOS. Naru does not bundle a video codec implementation.

## Trademarks

Naru is an independent project. It is not affiliated with, endorsed by or sponsored by
Microsoft. "Windows" and "Remote Desktop" are trademarks of the Microsoft group of
companies and are used only to describe compatibility.
