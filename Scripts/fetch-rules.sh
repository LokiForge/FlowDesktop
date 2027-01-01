#!/bin/sh
# Download a pinned MetaCubeX/meta-rules-dat snapshot, without requiring Git.
set -eu
cd "$(dirname "$0")/.."
dest=Resources/rules
mkdir -p "$dest"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
fetch() {
    name=$1
    blob=$2
    curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 --retry 2 \
        -H 'Accept: application/vnd.github.raw+json' \
        "https://api.github.com/repos/MetaCubeX/meta-rules-dat/git/blobs/$blob" \
        -o "$stage/$name"
}

# meta@113ba83fab9e7ac20a4ea7608764270ec7baa662, geo/{geosite,geoip}/{cn,private}.mrs
fetch cn-domain.mrs      f57532f0fdfbb0aa4fee71c9c18b253c06bc12ef
fetch cn-ip.mrs          d55faad210e4423fadaae1cfcb0e05392c8fd569
fetch private-domain.mrs b53c5b627e480d3a9907eab0f0bda7fce96726fe
fetch private-ip.mrs     888392fdb51cad554f21ec5e48c1280babb10a03
fetch LICENSE            f288702d2fa16d3cdf0035b15a9fcbc552cd88e7
(cd "$stage" && shasum -a 256 --check <<'CHECKSUMS'
0b8c7c4d9773471991dd65737fdb16f3bf1baf2512c8b764d4c235318f01b7c6  cn-domain.mrs
fd433638fa52f50a68faa91e2899899f51c02cf31bb300a4720e976e2873147d  cn-ip.mrs
df452ab1bfb572f366f00001fa4525f16f137dc670aed2c60af0100dc397d3ec  private-domain.mrs
65027bee3076ec49024935c0eb9e4b85a447687db384d4b8d2763b6c2566ec1f  private-ip.mrs
3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986  LICENSE
CHECKSUMS
)
install -m 644 "$stage"/* "$dest/"
