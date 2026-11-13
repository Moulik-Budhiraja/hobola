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
rm -f "$UT"/feed/*.zip
(cd "$UT/stage" && ditto -c -k --sequesterRsrc --keepParent "Hobola Update Test.app" "$UT/feed/HobolaUpdateTest-$3.zip")
SIG=$("$UT_SIGN_UPDATE" -f "$UT/keys/private.key" "$UT/feed/HobolaUpdateTest-$3.zip")
echo "$SIG"
cat > "$UT/feed/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Hobola Update Test</title>
    <item>
      <title>0.1.0 ($3)</title>
      <pubDate>$(date -R)</pubDate>
      <sparkle:version>$3</sparkle:version>
      <sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.4</sparkle:minimumSystemVersion>
      <enclosure url="http://127.0.0.1:$UT_PORT/HobolaUpdateTest-$3.zip" type="application/octet-stream" $SIG/>
    </item>
  </channel>
</rss>
XML
