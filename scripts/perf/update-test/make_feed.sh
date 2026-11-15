#!/bin/zsh
# make_feed.sh <installed build> <installed hidden 0|1> <feed build>: installs
# one build in $UT/Applications and puts a newer one in the local appcast,
# signed with the test key. Serve it with:
#   python3 -I -m http.server $UT_PORT --bind 127.0.0.1 --directory $UT/feed
# Make the key first: swift genkey.swift $UT/keys (CryptoKit, no keychain).
set -e
source "${0:A:h}/env.sh"
mkdir -p "$UT/feed"
"${0:A:h}/make_variant.sh" "$UT/Applications" $1 $2 | tail -1
"${0:A:h}/make_variant.sh" "$UT/stage" $3 0 | tail -1
rm -f "$UT"/feed/*.zip(N)
(cd "$UT/stage" && ditto -c -k --sequesterRsrc --keepParent "Hobola Update Test.app" "$UT/feed/HobolaUpdateTest-$3.zip")
"${0:A:h}/write_appcast.sh"
