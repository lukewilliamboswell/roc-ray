## Native paths for slash-separated repository paths and validated archive members.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Path

ArchivePath := [].{

	## Join components individually so verbatim Windows paths keep native separators.
	join : Path, Str -> Path
	join = |root, member| member.split_on("/").fold(root, |parent, component| parent.join(component))
}

## Slash separators are an archive convention, even when the root is verbatim Windows.
expect ArchivePath.join(Path.windows("\\\\?\\C:\\stage"), "System/Library/libSystem.tbd").display()
	== "\\\\?\\C:\\stage\\System\\Library\\libSystem.tbd"
