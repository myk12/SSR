# control/Makefile - synsusd and synsusctl, into build/control at the top of the repository (B).
#
# gRPC and protobuf come in two shapes and this file takes either:
#
#   DEPS set (default ~/opt/synsus-deps if it exists)  a self-built static
#     install, one prefix for protoc, grpc_cpp_plugin, headers and every
#     archive. pkg-config cannot describe it (its grpc .pc asks for an re2.pc
#     that was never installed), so the link line is every archive in
#     DEPS/lib in one group: the linker takes what is referenced.
#   DEPS empty  the distribution's packages (libgrpc++-dev,
#     protobuf-compiler-grpc): tools on PATH, libraries from pkg-config.
#
# grpc_cpp_plugin is gRPC's own protoc plugin; it writes the service stubs
# (synsus_control.grpc.pb.cc) that protoc alone does not know how to make.
#
#   make            everything
#   make clean
#   make DEPS=      force the distribution's install
#   make B=...      another build directory (default ../build/control)

DEPS   ?= $(wildcard $(HOME)/opt/synsus-deps)
KERNEL := ../kernel
B      ?= ../build/control

CXXFLAGS := -O2 -g -Wall -Wextra -std=c++20 -I. -I$(KERNEL) -I$(B)
CFLAGS   := -O2 -g -Wall -Wextra -I. -I$(KERNEL)

ifneq ($(DEPS),)
PROTOC   := $(DEPS)/bin/protoc
PLUGIN   := $(DEPS)/bin/grpc_cpp_plugin
CXXFLAGS += -isystem $(DEPS)/include
GRPCLIBS := -Wl,--start-group $(wildcard $(DEPS)/lib/*.a) -Wl,--end-group -lpthread -lrt -ldl -lm
else
PROTOC   := protoc
PLUGIN   := $(shell which grpc_cpp_plugin)
CXXFLAGS += $(shell pkg-config --cflags grpc++ protobuf)
GRPCLIBS := $(shell pkg-config --libs grpc++ protobuf) -lpthread
endif

GEN    := $(B)/synsus_control.pb.cc $(B)/synsus_control.grpc.pb.cc
PB_OBJ := $(B)/synsus_control.pb.o $(B)/synsus_control.grpc.pb.o
UAPI   := synsus_dev.h $(KERNEL)/synsus_uapi.h $(KERNEL)/synsus_regs.h

all: $(B)/synsusd $(B)/synsusctl

$(B):
	mkdir -p $(B)

# one protoc run makes both files (grouped target, GNU make >= 4.3)
$(GEN) &: synsus_control.proto | $(B)
	$(PROTOC) -I. --cpp_out=$(B) --grpc_out=$(B) --plugin=protoc-gen-grpc=$(PLUGIN) $<

# generated code is not ours to warn about
$(B)/%.pb.o: $(B)/%.pb.cc
	$(CXX) $(CXXFLAGS) -w -c -o $@ $<

$(B)/synsus_dev.o: synsus_dev.c $(UAPI) | $(B)
	$(CC) $(CFLAGS) -c -o $@ $<

$(B)/synsusd.o: synsusd.cpp synsus_cfg.h $(UAPI) $(GEN)
	$(CXX) $(CXXFLAGS) -c -o $@ $<

$(B)/synsusctl.o: synsusctl.cpp synsus_cfg.h $(KERNEL)/synsus_regs.h $(GEN)
	$(CXX) $(CXXFLAGS) -c -o $@ $<

$(B)/synsusd: $(B)/synsusd.o $(PB_OBJ) $(B)/synsus_dev.o
	@echo "  LD $@"
	@$(CXX) -o $@ $^ $(GRPCLIBS)

$(B)/synsusctl: $(B)/synsusctl.o $(PB_OBJ)
	@echo "  LD $@"
	@$(CXX) -o $@ $^ $(GRPCLIBS)

clean:
	rm -rf $(B)

.PHONY: all clean
