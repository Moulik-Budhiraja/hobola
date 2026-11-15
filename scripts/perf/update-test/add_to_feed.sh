#!/bin/zsh
# add_to_feed.sh <build>: puts another, newer build in the local appcast
# beside what's there, as a release coming out while one is downloaded.
set -e
source "${0:A:h}/env.sh"
"${0:A:h}/make_variant.sh" "$UT/stage" $1 0 | tail -1
(cd "$UT/stage" && ditto -c -k --sequesterRsrc --keepParent "Hobola Update Test.app" "$UT/feed/HobolaUpdateTest-$1.zip")
"${0:A:h}/write_appcast.sh"
