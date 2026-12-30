# Code on the Go Terminal Packages

Scripts to build [termux-packages](https://github.com/termux/termux-packages)
for [Code on the Go](https://github.com/appdevforall/CodeOnTheGo).

## How to build

### 1. Get source

Get this Git repository with :

```shell
git clone --recurse-submodules https://github.com/appdevforall/terminal-packages.git
```

### 2. Build packages

```shell
./build.sh -a aarch64
```

`build.sh` will patch `termux-packages` if needed, set up the output directories and then start building the packages. See [termux-packages wiki](https://github.com/termux/termux-packages/wiki) for more information about the build system, patches, build scripts, etc.

#### Our own packages

Packages that are not in `termux-packages` live in `packages/<name>/`, laid out like a `termux-packages` package (`build.sh` and any sources it builds). On every run, after patching, `build.sh` copies each of them into `termux-packages/packages/`, so they build like any other package and the copies always match `packages/`. To ship a change to one, raise `TERMUX_PKG_VERSION` or `TERMUX_PKG_REVISION` in its `build.sh`: `build-package.sh` skips a package it already built at the same version in the same container, and publishing keeps a published file of the same version. A change to an upstream package belongs in a patch instead: `build.sh` stops if one of our packages has the name of an upstream package or subpackage. It asks git which package folders are upstream, so `termux-packages` must be a git checkout (`git clone --recurse-submodules`).

| Package | What it is |
|---------|------------|
| `sqlite-brotli` | SQLite extension adding `encodeBrotli()` and `decodeBrotli()`. See [its README](packages/sqlite-brotli/README.md). |
| `sqlite-js` | SQLite extension for SQL functions written in JavaScript: [sqliteai/sqlite-js](https://github.com/sqliteai/sqlite-js) 1.4.4, which includes our changes. See [its README](packages/sqlite-js/README.md). |

The key specified with the `-s` option is the **public key** (**NOT** the private key!), which can be generated using :

```
gpg --export <key-id> > public-key.gpg
```

Run `build.sh -h` to learn more about the available build options.

### 3. Generate an APT repository

After the packages have been built, an APT repository can be generated with the following command :

```shell
./generate-apt-repo.sh
```

The APT repository will be created in the `output/repo` directory.

### 4. Sign the repository

The newly generated repository needs to be signed before it can be published. Sign the repository will the following command :

```shell
gpg --default-key <secret-key-id> --yes --pinentry-mode loopback --digest-algo SHA256 --clearsign -o ./output/repo/dists/stable/InRelease ./output/repo/dists/stable/Release
```

Where `<secret-key-id>` is the ID of the GPG secret key to be used for signing. Usually, this is the same key you used in [step 1](#build-packages). You may be prompted to enter the password for the GPG key.

**The repository must be signed after each time it is generated.**

### 5. Publish the repository

After signing, the contents of the `output/repo` directory can be published to a web hosting service or a S3-compatible storage server. Ensure that the directory structure is same as the repository URL.

For example, if the repository URL is `https://packages.appdevforall.org/apt/codeonthego-main`, then the contents of the `output/repo` directory must be stored in the `apt/codeonthego-main` directory of `packages.appdevforall.org`'s content root (usually, it's something like `/www/public/html/packages.appdevforall.org` in web hosting environments).

If you have SSH access to the web hosting service, then you can use `rsync` for incremental updates :

```
rsync -vrPL ./output/repo/* <user>@<host>:<content-root>/<repository-root>
```

Where :
- `<user>` is SSH server username.
- `<host>` is the SSH server hostname.
- `<content-root>` is the root directory of the website.
- `<repository-root>` is the directory where the repository should be stored.

### 6. Generate bootstrap packages

From the root directory of this repository, use the following command to generate the bootstrap packages :

```
./generate-bootstrap-archive.sh
```

Run the above script with `-h` to see available options.

The script generates two archives in the `output` directory :
- `bootstrap-<variant>-<arch>.zip` - bootstrap archive without compression (`zip -0`). This can be used for generating brotli-compressed archive.
- `bootstrap-<variant>-<arch>.zip.9` - this is `bootstrap-<arch>.zip` archive compressed with max ZIP compression (`zip -9`).

## Build in CI

The **Build packages** workflow (`.github/workflows/build-packages.yml`) builds named packages on GitHub's x86_64 runners. It does not publish them. Run it from **Actions → Build packages → Run workflow**, or :

```shell
gh workflow run build-packages.yml -f packages="jq tree" -f arch=both
```

- `packages` - space-separated names from `termux-packages/packages/` or our own `packages/`.
- `arch` - `aarch64`, `arm`, or `both` (one job per architecture, in parallel).
- `skip_dependencies` - build only the named packages (`build-package.sh -s`). Most packages need at least `libandroid-support`, so leave it off unless the package is known to build without its dependencies.

The builder image is built from the pinned submodule's `scripts/Dockerfile`, so its NDK and tools match our recipes. Dependencies are built from source on every run.

Each job uploads `packages-<arch>.tar` with the `.deb` files and `build.log`. A job fails if a built package still contains a `/data/data/com.termux/` path, unless the package is listed in `com-termux-path-exceptions.txt`.

### Publish to R2

Check `publish` to add the built packages to the apt repository on Cloudflare R2. The run then does this:

1. **Rehearse on stage.** It rebuilds the repository in `stage-packages-appdevforall-org` as prod's current packages plus the ones from this run.
2. **Wait for approval.** A reviewer of the `publish` environment approves or rejects the run in GitHub. Test the packages before approving. The run's `packages-<arch>` artifacts are the same files.
3. **Publish to prod.** It publishes the same files, without a rebuild, to `packages-appdevforall-org`, which serves `packages.appdevforall.org`.

**Stage is for rehearsal only.** Nothing is ever copied from stage to prod, and each rehearsal replaces the last one. To rehearse without publishing, reject the run. Approve within 7 days, when GitHub deletes the artifacts.

**Prod gets exactly what was rehearsed.** Before it uploads anything to prod, the run compares the SHA-256 of every package that prod would list with what stage lists. If one differs, is missing or is extra, it stops and prod stays as it was. This also happens if another run published or rehearsed in between: start a new run. After each upload, to stage and to prod, it downloads every package again and checks its SHA-256. The signed index files can differ between stage and prod, because they contain the time they were made.

`publish-apt-repo.sh` reads prod's current repository and verifies every package against its index. If nothing is stored under the repository's path yet, it starts a new repository instead, and it skips the index of an architecture that the published `Release` does not list yet. It adds packages that are new or have a higher version, and keeps the published file when the built version is the same or lower. It then regenerates the index with `generate-apt-repo.sh` and signs `InRelease` and `Release.gpg` with the key that matches `adfa-dev-team.gpg`. It uploads the `.deb` files before the index and never deletes a file.

The **Copy prod packages to stage** workflow (`.github/workflows/copy-prod-to-stage.yml`) makes the stage bucket an exact copy of prod.

Both workflows need the repository variables `CLOUDFLARE_ACCOUNT_ID` and `CLOUDFLARE_KEY_ID`, and the secrets `CLOUDFLARE_SECRET_ACCESS_KEY` (an R2 key that can read and write both buckets), `TERMUX_PACKAGE_PRIVATE_GPG_KEY` and, if the key has one, `TERMUX_PACKAGE_GPG_PASSPHRASE`.

# License

```
Copyright (C) 2025 Akash Yadav
 
This file is part of The Scribe Project.

Scribe is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

Scribe is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with Scribe.  If not, see <https://www.gnu.org/licenses/>.
```
