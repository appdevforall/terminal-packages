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
- `install_deps` - download each dependency that `packages.appdevforall.org` has at the recipe's version instead of building it (`build-package.sh -i`), and build the rest. Dependencies always come from prod, even with `staging` on, because stage has no public URL: a dependency that is only on stage is built again, and publishing keeps the copy stage already has. To use a new dependency, promote it before building the packages that need it, for example NumPy before PyTorch. Can't be combined with `skip_dependencies`.

The builder image is built from the pinned submodule's `scripts/Dockerfile`, so its NDK and tools match our recipes. Without `install_deps`, dependencies are built from source on every run.

Each job uploads `packages-<arch>.tar` with the `.deb` files and `build.log`. A job fails if a built package still contains a `/data/data/com.termux/` path, unless the package is listed in `com-termux-path-exceptions.txt`.

### Publish to R2

Check `publish` to add the built packages to the apt repository on Cloudflare R2. `staging`, on by default, publishes to the `stage-packages-appdevforall-org` bucket; uncheck it to publish to `packages-appdevforall-org`, which serves `packages.appdevforall.org`.

`publish-apt-repo.sh` reads the bucket's current repository and verifies every package against its index. If nothing is stored under the repository's path yet, it starts a new repository instead, and it skips the index of an architecture that the published `Release` does not list yet. It adds packages that are new or have a higher version, and keeps the published file when the built version is the same or lower. It then regenerates the index with `generate-apt-repo.sh` and signs `InRelease` and `Release.gpg` with the key that matches `adfa-dev-team.gpg`. It uploads the `.deb` files before the index and never deletes a file.

The **Withdraw packages** workflow (`.github/workflows/withdraw-packages.yml`) takes packages out of the repository with `withdraw-apt-repo.sh`. It reads and verifies the bucket's repository like a publish, drops every architecture of the named packages from the index, regenerates the index with `generate-apt-repo.sh`, signs it and uploads it, and only then deletes the packages' `.deb` files. It stops before changing anything if a named package is not in the index, or if a package that stays depends on one being withdrawn (in `Depends` or `Pre-Depends`, even as an alternative); withdraw the dependents too, or keep the package. If a `.deb` fails to delete after the new index is uploaded, it tries the rest, lists the files left to delete by hand and fails. Before the upload it lists every file it will delete. If a run is cancelled or stops after the upload but before the deletes, running Withdraw again stops with "Not in the index", because the new index no longer lists those packages. Delete the listed files by hand then: no index lists them, but they can be downloaded from their direct URLs until they're deleted. It withdraws from stage by default; withdraw from stage, test, then promote. With `staging` off it changes prod directly, and only if `confirm_prod` is `withdraw from prod`. Withdraw the same packages from stage as well: stage still lists them, so the next promote would put them back in prod. Never delete a `.deb` that an index lists by hand: the next publish to that bucket fails its check of the published packages.

The **Copy prod packages to stage** workflow (`.github/workflows/copy-prod-to-stage.yml`) makes the stage bucket an exact copy of prod.

The **Promote codeonthego-main from stage to prod** workflow (`.github/workflows/promote-stage-to-prod.yml`) copies `apt/codeonthego-main` from the stage bucket to prod, `.deb` files first and then the signed index. It deletes nothing in prod, so a package withdrawn on stage leaves its `.deb` file in prod. No index lists that file, so apt never fetches it and a publish neither checks it nor indexes it again, but it can still be downloaded from its direct URL until someone deletes it, and **Copy prod packages to stage** copies it back to stage. For a security or licensing withdrawal, delete the file from the prod bucket by hand once the promote is done. Deleting a file that no index lists is safe. Raise the package's `TERMUX_PKG_REVISION` before publishing it again: publishing uploads a `.deb` only when no file of that name and size is stored, so a rebuild of the same version could leave the old file in place under the new index.

#### Torn index

Publishing and withdrawing upload the index in the order `Packages`, `Release`, `Release.gpg`, `InRelease`; Promote copies the index files in no particular order. A run that stops partway, or a stage publish that runs during Promote, leaves a torn index, and `apt update` fails on devices with a hash mismatch. Before changing anything, every publish and withdrawal checks that each `Packages` file matches its hash in `Release`, that `Release.gpg` is a signature of `Release` by the key in `adfa-dev-team.gpg`, and that `InRelease` is signed by that key and holds exactly `Release`. If not, it stops with "The index at ... is torn", lists what disagrees, prints the SHA256 of the published `Release`, and changes nothing. To recover:

1. Don't promote while stage is torn.
2. **Stage:** run **Copy prod packages to stage**, then repeat the publishes and withdrawals meant for stage.
3. **Prod, torn by Promote:** once stage reads cleanly (wait for any stage publish to finish), run Promote again. It replaces prod's whole index with stage's.
4. **Otherwise:** on a branch, add `COTG_ACCEPT_TORN_INDEX: "<sha256>"` to the `env` of the step that writes to that bucket (`Publish` in Build packages, or `Withdraw`). Use the SHA256 of the published `dists/stable/Release` that the torn error printed. Have it reviewed, and run that workflow once from the branch with `--ref`. The tear is accepted only while the published `Release` has exactly that hash, so a value left on a branch can't accept a later tear: the run rewrites `Release`, and any other value stops as before. It still checks every `.deb` against the `Packages` files it reads, then uploads a new, signed index that lists exactly those packages. After a publish stopped partway, those are the new `Packages` files, whose `.deb` files were uploaded first. To repair a withdrawal that stopped partway, use `Publish`, not `Withdraw`: if the new `Packages` files were uploaded, they no longer list the withdrawn packages, so Withdraw stops with "Not in the index". If the withdrawal left an architecture with no packages, often `all`, that architecture's old `Packages` file is still in place, so Publish lists its withdrawn packages again. Afterwards, run Withdraw again for any withdrawn package that is still listed. Then, of the files the withdrawal listed, delete by hand only those that no index lists. After Promote they may be stage's or prod's, so check the run's "Adding" and "Updating" lines and promote again if packages are missing. Delete the branch afterwards.

Publishing and these workflows need the repository variables `CLOUDFLARE_ACCOUNT_ID` and `CLOUDFLARE_KEY_ID` and the secret `CLOUDFLARE_SECRET_ACCESS_KEY` (an R2 key that can read and write both buckets). Publishing and withdrawing also need the secrets `TERMUX_PACKAGE_PRIVATE_GPG_KEY` and, if the key has one, `TERMUX_PACKAGE_GPG_PASSPHRASE`.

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
