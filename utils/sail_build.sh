#!/bin/bash
set -x
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$ROOT/utils/paths.sh"    # 路径统一配置（唯一出处）
export PATH=$HOME/.local/bin:$PATH
export https_proxy=http://${EDA_PROXY:-proxy.example.com}:7898 http_proxy=http://${EDA_PROXY:-proxy.example.com}:7898
OPAMROOT="${OPAMROOT:-$QY_SAIL_OPAMROOT}"
export OPAMYES=1 OPAMROOT
opam init --bare --disable-sandboxing -y --root "$OPAMROOT" || exit 10
eval $(opam env --root "$OPAMROOT" --switch=sail --set-switch) 2>/dev/null
opam switch create sail ocaml-base-compiler.5.1.1 -y || exit 11
eval $(opam env --root "$OPAMROOT" --switch=sail --set-switch) || exit 12
opam install -y sail || exit 13
command -v sail && sail --version
