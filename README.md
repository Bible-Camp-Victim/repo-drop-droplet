# Repo Drop

Push a folder to GitHub from the notch: choose it on the widget, pick a repository, press Push.

Repo Drop is a droplet for [Droppy](https://getdroppy.app). It is not made by or affiliated with GitHub.

![Repo Drop on the shelf](docs/02-folder.png)

![A push from start to finish](docs/how-it-works.gif)

## What it does

- **Choose a folder** by pressing the widget's icon.
- **Pick where it goes**: one of your repositories, or a new one named after the folder, private or public.
- **Add files** puts the folder's files into the repository and removes nothing.
- **Replace all** makes the repository's files exactly the folder's.
- Either way it is one ordinary commit on top of what is there, never a forced push, so the repository's history keeps every earlier version.
- The folder's `.gitignore` is followed, `.DS_Store` is left out, and nothing is written into the folder.
- While a push runs, the notch shows a running icon and how far the upload is.

## Linking your account

Open Repo Drop's page in Droppy's settings and either

- press **Use its sign-in** to link with the account the GitHub CLI (`gh`) is signed in to, or
- paste a **personal access token**: a classic token with the `repo` scope, or a fine-grained one with read and write access to Contents. Add the `workflow` scope if you push GitHub Actions files.

The token is kept in your Keychain and is sent only to GitHub. Commits are written with your GitHub name and your account's no-reply address.

## What it needs

- Droppy 15.3 or later.
- Git on the Mac. Apple's command line tools install it: run `xcode-select --install` in Terminal.

## From a script or a Shortcut

Opening `droppy://droplet/repo-drop/folder?path=/full/path/to/folder` puts that folder on the widget. It only chooses the folder: nothing is pushed until you press Push.

## Good to know

- While a file is dragged to the notch, Droppy shows its own actions (Keep, Transform and so on), so a folder is chosen with the widget's icon rather than dropped on it.
- An empty folder is never pushed, so Replace all cannot empty a repository by accident.
- A folder that contains another Git repository is refused with its name, because Git would record a link to it instead of its files.
- Files over GitHub's 100 MB limit are refused by GitHub; nothing is pushed then.
- The repository list holds the hundred you pushed to most recently.

## Permissions

- **Network**: talks to github.com and api.github.com, nothing else.
- **Shelf**: keeps the shelf open while a push runs.
- **Sound**: Droppy's tick and success cue.

## License

MIT. See [LICENSE](LICENSE).
