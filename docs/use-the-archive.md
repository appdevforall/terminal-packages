# Keep using `apt` without upgrading Code On The Go

Old versions of Code On The Go (app id `com.itsaky.androidide`) download packages from `packages.appdevforall.org/apt/termux-main`. That repository has moved to the archive. To keep `apt` working without upgrading, point your device at the archive.

The file to edit is:

```
$PREFIX/etc/apt/sources.list
```

That is `/data/data/com.itsaky.androidide/files/usr/etc/apt/sources.list`.

In the Code On The Go terminal, run:

```sh
sed -i 's|https://packages.appdevforall.org/apt/termux-main/*|https://archive.appdevforall.org/terminal-packages/apt/termux-main|' $PREFIX/etc/apt/sources.list
apt update
```

The file must now contain this line:

```
deb https://archive.appdevforall.org/terminal-packages/apt/termux-main stable main
```

The archive is frozen. Its packages are signed with the same key, but they will not get updates. To get updates, upgrade to the new Code On The Go.
