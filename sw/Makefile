# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Build the freestanding Gemmlet C driver as a static library.
#   make -C sw          -> libgml.a
#   make -C sw test     -> pytest against the cycle model
#   make -C sw clean

CC      ?= cc
AR      ?= ar
CFLAGS  ?= -std=c99 -O2 -Wall -Wextra -Werror
PYTHON  ?= python3

OBJ := gml.o

.PHONY: all test clean

all: libgml.a

libgml.a: $(OBJ)
	$(AR) rcs $@ $^

gml.o: gml.c gml.h
	$(CC) $(CFLAGS) -c -o $@ $<

test:
	$(PYTHON) -m pytest tests/test_gml.py -q

clean:
	rm -f $(OBJ) libgml.a
