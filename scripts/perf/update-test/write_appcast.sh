#!/bin/zsh
# write_appcast.sh: the local appcast, with an item for every build zipped
# in $UT/feed, each signed with the test key.
set -e
source "${0:A:h}/env.sh"
items=""
for zip in "$UT"/feed/HobolaUpdateTest-*.zip(N); do
  build=${${zip:t:r}#HobolaUpdateTest-}
  sig=$("$UT_SIGN_UPDATE" -f "$UT/keys/private.key" "$zip")
  items+="
    <item>
      <title>0.1.0 ($build)</title>
      <pubDate>$(date -R)</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.4</sparkle:minimumSystemVersion>
      <enclosure url=\"http://127.0.0.1:$UT_PORT/${zip:t}\" type=\"application/octet-stream\" $sig/>
    </item>"
done
cat > "$UT/feed/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Hobola Update Test</title>$items
  </channel>
</rss>
XML
echo "appcast: $(grep -o '<sparkle:version>[0-9]*' "$UT/feed/appcast.xml" | sed 's/.*>//' | tr '\n' ' ')"
