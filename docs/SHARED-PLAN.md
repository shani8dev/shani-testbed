# shani-testbed: its part of the shared architecture

The plan for all repos is `../shani-shell/docs/SHARED-ARCHITECTURE.md` (https://github.com/shani8dev/shani-shell/blob/master/docs/SHARED-ARCHITECTURE.md). Read it first; its rules apply
here. This file is only this repo's part; change the plan there, not here.

**Role:** real boots for the plan's checks.

**Do as much of this as your task allows** (never breaking a consumer), and
add a line to the plan's Status section when you finish something:

- Phase 0: a slot test that the Varlink domain service starts by socket activation and answers as the desktop user.
- Phase 2: a slot test that exactly one process owns the phone service and a test call rings.
- Shared stand-ins live with the services repo once it exists; slot tests run the real ones.
