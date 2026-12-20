<p align="center"><img src="art/icon.png" width="96" alt="Grumpy Shark"></p>

# Grumpy Shark Addon Updater

A free, ad-free addon updater for **World of Warcraft: Forever**, for Windows. Keeps your addons fresh. Grumbles about it.

It downloads updates straight from where the addon authors publish them: **GitHub releases**, **CurseForge** and **WoWInterface**. No account, no ads, nothing running in the background.

## Install

1. Click the green **Code** button on this page → **Download ZIP**.
2. Unzip it somewhere you'll keep it, for example `Documents\Grumpy Shark Updater`.
3. Double-click **`Setup.cmd`**. It puts a **Grumpy Shark Updater** shortcut on your desktop.
4. Open the shortcut. It finds your WoW folder by itself (or click **Change folder**).
5. Click **Find my addons**, tick the ones you want kept updated, and click **Add ticked**.

That's it. From then on, open it and click **Update now** whenever it says updates are waiting.

## Using it

| | |
|---|---|
| **Update** tick box | Untick an addon to keep it on the version you have. |
| **Update now** | Installs every ticked addon that has a new version. |
| **Undo last update** | Puts back the versions from before your last update. Old copies are kept in the `backups` folder (last 3 updates). |
| **Find my addons** | Looks through your AddOns folder for addons it knows how to update. |
| Link box | In the Find my addons window: add an addon it didn't find by pasting its GitHub or CurseForge link (or CurseForge Project ID). |
| Right-click a row | **Stop tracking this addon** (its files are left alone). |

WoW can stay open while it updates. Type `/reload` in game afterwards.

**Check when Windows starts:** tick the box under the list and it checks quietly each time you sign in. A small shark notice pops up only when updates are waiting; click it to open the updater.

**Addons it can't find** aren't published for Forever on GitHub, CurseForge or WoWInterface (for example Wago-only addons). Those are simply left alone. Update them by hand.

Your addon settings (the `WTF` folder) are never touched.

## Updating the updater

When a new version is out, a **"New version available - click to update"** link appears at the top of the window. Click it and say Yes: it updates itself and reopens. Your addon list, backups and any art you added are kept.

Updates are **signed** (from the first release after 1.0.9): the updater checks each new version against imtehbst's signing key before installing it, so nobody else can slip in a fake update, even by taking over the GitHub page. If a version isn't signed correctly it says **Update refused**, installs nothing and leaves everything as it was.

On version 1.0.2 or older, the link only opens the download page. Download the new ZIP and unzip it **over your old folder** once; after that, updates are one click.

## Notes

- Windows only (uses the PowerShell that comes with Windows).
- WoW Forever only.
- CurseForge has no free official access for apps like this, so it reads CurseForge's public website data. If CurseForge changes their site, those addons may show "Couldn't check" until this is updated.
- `Update-Addons.ps1` is a text-only version: `-DryRun` shows what would change, `-Restore` undoes the last update.

## Making a release (imtehbst only)

Releases are signed with a private key that lives only on your PC. Players' updaters (from the first version with this
code onward) refuse any update that isn't signed with it.

**Once: switch signing on** (in your git clone, in PowerShell):

1. `powershell -ExecutionPolicy Bypass -File tools\Sign-Release.ps1 -NewKey`
   - It saves the **private key** to `%USERPROFILE%\GrumpySharkSigning\grumpy-shark-release.private.xml` and writes the
     matching **public key** into `UpdaterCore.ps1`.
   - **Keep the private key secret.** Never upload, email, or share it, and never copy it into the updater folder or a
     synced/shared folder. Anyone with it can push updates to every player.
   - **Back it up** (a USB stick kept somewhere safe). If it's lost you can't sign updates any more, and every player
     would have to download the ZIP by hand once.
2. Commit and push the `UpdaterCore.ps1` change (only the public key is in it; the private key is never in the repo).

**Every release:**

1. Bump `VERSION` (for example `1.0.10`), commit and push to `main`.
2. `powershell -ExecutionPolicy Bypass -File tools\Sign-Release.ps1`
   It refuses if you have uncommitted changes, builds `release-out\grumpy-shark-updater-<version>.zip` from your
   commit, signs it (`.zip.sig`), and checks the signature with the same code players run.
3. On GitHub: **Releases → Draft a new release**, tag `v<version>` (exactly the VERSION, with a `v`) on `main`, and drag
   **both** files from `release-out` into the release. Publish.
4. Check the release shows both files. A release without them is refused by players' updaters (nothing breaks; they
   just stay on their version until you add the files).

**Moving over from 1.0.9:** 1.0.9 has no signature check, so it installs the first signed-capable version from GitHub's
source zip as before (do the "Once" steps *before* that release, so it already carries your key). From then on, only
signed releases install. If the key line in `UpdaterCore.ps1` is empty, signing is off and updates work as in 1.0.9.

`tests\Test-Signature.ps1` checks all of this offline with a throwaway key.

MIT licensed. Made by imtehbst.
