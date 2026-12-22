# 0006 what a module tier promises

status: proposed

## context

[design.md](../design.md) lists the standard library in core, second and
later tiers. The order says what to write first. It does not say what a tier
promises of a module, and modules of the core and second tiers ship side by
side: [`cosmic.fs`] is core, [`cosmic.http`] and [`cosmic.zip`] are second.

## question

What test, documentation, portability and maintenance evidence moves a module
from one tier to the next, and is a second-tier module that ships held to the
same bar as a core one? The other answer is that a tier is a reading
order alone, and every shipped module meets one bar.

[`cosmic.fs`]: ../../cosmic/fs.tl
[`cosmic.http`]: ../../cosmic/http/init.tl
[`cosmic.zip`]: ../../cosmic/zip.tl
