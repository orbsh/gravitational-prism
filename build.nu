#!/usr/bin/env nu
# Build the stack's images, in the one order that works.
#
#   nu build.nu                # gravity, krystallizer, prism
#   nu build.nu krystallizer   # just one (whatever it copies from must already exist)
#
# The Dockerfiles live in their own repos, and every COPY in them addresses a
# WORKSPACE-shaped tree (`aura/`, `gravity/`, `prism/` …) because these repos depend on
# each other by path: aura, effector and induction are not published crates, so a
# repo-shaped context cannot build prism at all. This script assembles that tree once
# and points every build at it.
#
# A copy, not `--file prism/Dockerfile ~/world`: ~/world is 20 GB. The six repos are a
# few MB of sources without target/ and .git/, and a copy means every engine sees the
# same context (podman wants --ignorefile, docker reads .dockerignore, and neither reads
# a per-Dockerfile ignore the same way).
#
# Every build runs with CARGO_HOME=/root/.cargo whatever the base image's own convention
# is (`rust:*` ships /usr/local/cargo), so one mount pair serves both builders — the
# rust one and the python-plus-rustup one.
#
# The host's cargo cache is mounted into every build. Without it a build is a fresh
# download of ~500 crates and three git repositories, and GitHub's git endpoint times
# out on this network often enough that the build fails for no reason of its own. The
# target directories are mounted too, so touching one repo does not recompile five.
use lib.nu *

def main [
    ...wanted: string  # which images (default: gravity, krystallizer, prism)
] {
    let names = if ($wanted | is-empty) { $IMAGE_ORDER } else { $wanted }
    let root = (($env.XDG_CACHE_HOME? | default ($env.HOME | path join ".cache")) | path join "gravitational-prism")
    let context = ($root | path join "context")
    let reg = (registry)
    let engine = ($env.ENGINE? | default "podman")
    let cargo_home = ($env.CARGO_HOME? | default ($env.HOME | path join ".cargo"))
    let src = (world)

    mkdir $context
    mkdir ($root | path join "target")

    for repo in $REPOS {
        let from = ($src | path join $repo)
        let to = ($context | path join $repo)
        # A private checkout is not the deployment's business, and target/ is artifacts
        # the build regenerates anyway.
        let copied = (^rsync -a --delete --exclude "target/" --exclude ".git/" $"($from)/" $"($to)/" | complete)
        if $copied.exit_code != 0 {
            error make { msg: $"rsync of ($repo) failed: ($copied.stderr | str trim)" }
        }
    }

    # The renderer bundle is a DEPLOYMENT INPUT, not repo content: the image carries an
    # artifact, not a toolchain. It is TAKEN FROM THE RENDERER'S RELEASE, not built here: a
    # bundle is the thing fluxen's own CI cut from a tag with a pinned trunk, and building one
    # here would mean a wasm toolchain on every deploy host (and a second artifact nobody
    # verified). Every file the release's manifest names is checked against its sha256 before
    # anything is staged, so a truncated download or a moved tag fails here, not in a browser.
    # The pin is `FLUXEN_TAG` — bump it with the venues' other deployment facts.
    # A layout is NOT staged any more: the screen is an application's answer to `ui:connect`,
    # so a file would only say that no application answered.
    let venue = ($context | path join "venue")
    # The venue dir is REBUILT, not updated in place: an artifact left in the context by an older
    # build (a directory this script no longer stages) would ride into the image unnoticed.
    ^rm -rf $venue
    mkdir $venue
    let dist = ($venue | path join "dist")
    let fluxen_tag = ($env.FLUXEN_TAG? | default "v0.3.11")
    let tarball_url = $"https://github.com/orbsh/fluxen/releases/download/($fluxen_tag)/fluxen-ui-($fluxen_tag).tar.gz"
    let tarball = ($venue | path join "fluxen-ui.tar.gz")
    let fetched = (^curl -fL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors --connect-timeout 20 -o $tarball $tarball_url | complete)
    if $fetched.exit_code != 0 {
        error make { msg: $"the renderer bundle would not download from ($tarball_url): ($fetched.stderr | str trim)" }
    }
    mkdir $dist
    let unpacked = (^tar -xzf $tarball -C $dist | complete)
    if $unpacked.exit_code != 0 {
        error make { msg: $"the renderer bundle would not unpack: ($unpacked.stderr | str trim)" }
    }
    ^rm $tarball

    let manifest_path = ($dist | path join "manifest.json")
    if not ($manifest_path | path exists) {
        error make { msg: $"the bundle from ($fluxen_tag) carries no manifest.json — nothing to verify it against" }
    }
    let manifest = (open $manifest_path)
    for entry in ($manifest.files | transpose name meta) {
        let path = ($dist | path join $entry.name)
        if not ($path | path exists) {
            error make { msg: $"($fluxen_tag) names ($entry.name) and does not carry it" }
        }
        let got = (open --raw $path | hash sha256)
        if $got != $entry.meta.sha256 {
            error make { msg: $"($entry.name) does not match the manifest: ($got) vs ($entry.meta.sha256)" }
        }
    }
    # THE PAGE IS THE HOST'S (fluxen ADR-0045/0046; prism ADR-0059 §1). The release's index.html is a
    # zero-config default that cannot report where the page stands; the venue's own page does. Staged
    # AFTER the manifest check, which verified the release — this file is prism's, not the bundle's.
    let paged = (^cp ($src | path join "prism/deploy/index.html") ($dist | path join "index.html") | complete)
    if $paged.exit_code != 0 {
        error make { msg: $"the venue page would not stage: ($paged.stderr | str trim)" }
    }
    print $"venue (ansi green)staged(ansi reset)  bundle ← fluxen ($fluxen_tag), (($manifest.files | columns | length)) files verified, page ← prism/deploy → ($venue)"

    for name in $names {
        let target = ($root | path join "target" $name)
        mkdir $target
        print $"(ansi green)=== ($name)(ansi reset)"
        let out = (^$engine build
            --network=host
            --env CARGO_NET_RETRY=10
            --env CARGO_HTTP_TIMEOUT=180
            --env CARGO_HOME=/root/.cargo
            --build-arg $"http_proxy=($env.http_proxy? | default '')"
            --build-arg $"https_proxy=($env.https_proxy? | default '')"
            --build-arg $"RUSTUP_DIST_SERVER=($env.RUSTUP_DIST_SERVER? | default '')"
            --volume $"($cargo_home)/registry:/root/.cargo/registry:z"
            --volume $"($cargo_home)/git:/root/.cargo/git:z"
            --volume $"($target):/src/($name)/target:z"
            --build-arg $"GUESTS_IMAGE=($reg)/gravity:latest"
            -t $"($reg)/($name):latest"
            -f $"($context)/($name)/Dockerfile"
            $context
            | complete)
        if $out.exit_code != 0 {
            print ($out.stdout | lines | last 20 | str join (char nl))
            error make { msg: ($out.stderr | lines | last 20 | str join (char nl)) }
        }
    }

    print ""
    let ours = $IMAGE_ORDER | each {|name| $"($reg)/($name):latest" }
    let sizes = (^$engine images --format "{{.Repository}}:{{.Tag}}  {{.Size}}" | complete | get stdout | lines
        | where {|line| ($ours | any {|image| $line | str starts-with $image }) })
    print ($sizes | str join (char nl))
}