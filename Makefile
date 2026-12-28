# Building and installing agweb from this checkout. The scripts do the work; see their headers.
#   make            build build/Agweb.app and link bin/agweb (refuses while that app runs)
#   make install    copy the app to /Applications (PREFIX=~/Applications for another place)
#   make test       unit tests
#   make selftest   every verb, in a throwaway instance on its own root; the app you use is untouched
#   make crowd      several agents at work in the agweb you use, to interact with by hand (ARGS="--minutes 5 --ask")
PREFIX ?= /Applications
APP := build/Agweb.app
INSTALLED := $(PREFIX)/Agweb.app
export CC := /usr/bin/clang

# With only the Command Line Tools (no Xcode), swift-testing needs its paths.
CLT := /Library/Developer/CommandLineTools/Library/Developer
ifeq ($(wildcard /Applications/Xcode*.app),)
TESTFLAGS := -Xswiftc -F -Xswiftc $(CLT)/Frameworks -Xlinker -F -Xlinker $(CLT)/Frameworks \
	-Xlinker -rpath -Xlinker $(CLT)/Frameworks -Xlinker -rpath -Xlinker $(CLT)/usr/lib
endif

.PHONY: all build install test selftest crowd clean

all: build

build:
	./scripts/build.sh

# Overwriting a running signed app gets it killed with every agent's session, so a running one stops the install.
# The copy is made beside the old app and swapped in, so a failed copy leaves the old one whole. The command line
# tool and the agent skill are links into the installed app: Help ▸ Install Command Line Tool and Install Agent
# Skill, once.
install: build
	@if pgrep -f "$(INSTALLED)/Contents/MacOS/agweb" >/dev/null; then \
		echo "agweb is running from $(INSTALLED); quit it first (agweb quit), then make install again" >&2; exit 1; fi
	mkdir -p "$(PREFIX)"
	rm -rf "$(INSTALLED).new"
	ditto "$(APP)" "$(INSTALLED).new"
	rm -rf "$(INSTALLED)"
	mv "$(INSTALLED).new" "$(INSTALLED)"
	@echo "installed $(INSTALLED); open it, then Help ▸ Install Command Line Tool links /usr/local/bin/agweb"

test:
	swift test $(TESTFLAGS)

selftest:
	AGWEB_CLI=$$(./scripts/build.sh --test) ./scripts/selftest.sh

crowd:
	./scripts/crowd.py $(ARGS)

clean:
	rm -rf .build build bin
