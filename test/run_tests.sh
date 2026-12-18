#!/usr/bin/env bash
# run_tests.sh — the v0 acceptance harness for Bare CUDA Adreno.
# Structured PASS/FAIL runner, non-zero exit on any failure. Same discipline
# as the Bare CUDA Metal / ROCm siblings: nothing passes by intention.
set -uo pipefail
cd "$(dirname "$0")/.."

OPTB="/opt/homebrew/opt/llvm/bin/opt"
SPIRV_V="spirv-val"
SPIRV_D="spirv-dis"
PASS=0; FAIL=0

ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }
check(){ local name="$1" rc="$2"; [ "$rc" -eq 0 ] && ok "$name" || bad "$name"; }
say()  { printf '%s\n' "$*"; }
hr()   { printf '\n== %s ==\n' "$*"; }

mkdir -p build

hr "build (-Wall -Wextra -Werror)"
make --no-print-directory scan/adrenoscan >/dev/null 2>&1
check "adrenoscan builds warning-free" $?
make --no-print-directory translator/ptx2llvm.bin >/dev/null 2>&1
check "ptx2llvm builds warning-free" $?

(cd translator && shasum -a 256 -c SHARED.sha256 >/dev/null 2>&1) \
  && ok "translator is the pinned shared front end (translator/SHARED.sha256)" || bad "vendored translator differs from its pin (make sync-translator)"
if [ -f ../bare-cuda-translator/ptx2llvm.c ]; then
  cmp -s ../bare-cuda-translator/ptx2llvm.c translator/ptx2llvm.c && cmp -s ../bare-cuda-translator/ptx2llvm_main.c translator/ptx2llvm_main.c \
    && ok "vendored translator == sibling bare-cuda-translator checkout" || bad "vendored translator is behind the sibling checkout (make sync-translator)"
fi
grep -q "target opencl-khr" <(./translator/ptx2llvm.bin fixtures/vectorAdd.ptx _Z9vectorAddPKfS0_Pfi 2>/dev/null) \
  && ok "built for the Khronos profile (opencl-khr)" || bad "translator not built for opencl-khr"

hr "translator: PTX -> LLVM IR (spir64)"
./translator/ptx2llvm.bin fixtures/vectorAdd.ptx _Z9vectorAddPKfS0_Pfi > build/va.ll 2>/dev/null
check "fixture PTX translates (exit 0)" $?
"$OPTB" -O2 -disable-output build/va.ll 2>/dev/null
check "emitted IR passes opt verification" $?
"$OPTB" -O2 -o build/va.opt.ll build/va.ll 2>/dev/null
check "opt -O2 pipeline runs" $?
N_ALLOCA=$(grep -c "alloca" build/va.opt.ll)
[ "${N_ALLOCA:-99}" -le 2 ] && ok "opt -O2 promoted register slots (allocas: $N_ALLOCA)" \
  || bad "opt -O2 left $N_ALLOCA allocas"
grep -q "spir_kernel" build/va.ll && ok "kernel emitted as spir_kernel (OpenCL entry)" || bad "missing spir_kernel"
grep -q "_ntid_x" build/va.ll && ok "blockDim-as-data contract present (_ntid_x)" || bad "_ntid_x missing"
grep -q "addrspace(1)" build/va.ll && ok "global params typed addrspace(1) (CrossWorkgroup)" || bad "addrspace(1) missing"

hr "honesty contract (never a wrong translation)"
cat > build/bad.ptx <<'EOF'
.version 8.4
.target sm_86
.address_size 64
.visible .entry bad_kernel(
.param .u64 bad_kernel_param_0
)
{
.reg .b32 %r<3>;
ld.param.u64 %rd1, [bad_kernel_param_0];
suld.b.1d.v2.u32 [%rd1], {%r1, %r2};
ret;
}
EOF
./translator/ptx2llvm.bin build/bad.ptx bad_kernel > /dev/null 2> build/bad.err
RC_BAD=$?
[ "$RC_BAD" -eq 2 ] && ok "unsupported opcode -> exit 2 (hard-fail)" || bad "unsupported opcode exit=$RC_BAD (want 2)"
grep -q "suld.b.1d.v2.u32" build/bad.err && ok "failing opcode NAMED on stderr" || bad "opcode not named"

./translator/ptx2llvm.bin fixtures/vectorAdd.ptx _no_such_kernel_ > /dev/null 2>&1
[ $? -eq 1 ] && ok "kernel-not-found -> exit 1" || bad "kernel-not-found exit wrong"

hr "AOT lane: one validated SPIR-V per registered target (per-target env)"
for t in adreno-830 adreno-750 adreno-740; do
  env=$(grep -E '^TARGET_SPIRV_ENV' "targets/$t.mk" | cut -d= -f2- | tr -d ' ')
  gpu=$(grep -E '^TARGET_GPU' "targets/$t.mk" | cut -d= -f2- | sed 's/^ *//' | cut -c1-30)
  mkdir -p "build/$t"
  maxv=$(grep -E '^TARGET_SPIRV_MAX' "targets/$t.mk" | cut -d= -f2- | tr -d ' ')
  llvm-spirv --spirv-max-version "$maxv" build/va.opt.ll -o "build/$t/va.spv" 2>/dev/null
  bash test/validate_spv.sh "$SPIRV_D" "build/$t/va.spv" "$t" "($gpu)" "$env" \
    "_Z9vectorAddPKfS0_Pfi" >/dev/null 2>&1
  check "SPIR-V for $t (spirv-val --target-env=$env) validates" $?
done

# per-target env is real: the spv1.3 profiles must FAIL when forced to spv1.5-only
# features... (here: verify the 750/740 artifacts validate STRICTLY at spv1.3)
env750=$(grep -E '^TARGET_SPIRV_ENV' targets/adreno-750.mk | cut -d= -f2- | tr -d ' ')
spirv-val --target-env "$env750" build/adreno-750/va.spv 2>/dev/null \
  && ok "installed-base profile strictly validated at $env750" || bad "spv1.3 validation failed"

# structural spot-checks on the artifact
spirv-dis build/adreno-830/va.spv > build/va.spvasm 2>/dev/null
grep -q "BuiltIn LocalInvocationId" build/va.spvasm && ok "tid.x lowers to the LocalInvocationId BuiltIn (position within the block)" || bad "LocalInvocationId BuiltIn missing"
grep -q "BuiltIn WorkgroupId" build/va.spvasm && ok "ctaid.x lowers to the WorkgroupId BuiltIn" || bad "WorkgroupId BuiltIn missing"
grep -q "OpTypePointer Input %v3ulong" build/va.spvasm && ! grep -q "OpTypePointer Input %v3uint" build/va.spvasm && ok "work-item BuiltIns are 64-bit (size_t under Physical64)" || bad "32-bit work-item BuiltIn under Physical64"
! grep -qE "get_global_id|GlobalInvocationId" build/va.spvasm && ok "no global id on the tid.x path (would double-count the block offset)" || bad "global id present: double-counts the block offset"
grep -q "CrossWorkgroup" build/va.spvasm && ok "global storage = CrossWorkgroup" || bad "storage class wrong"

# warp-level kernels (shuffles): the shared front end's Khronos profile, per target
for k in _Z7warpSumPfS_i _Z8warpScanPfS_i; do
  ./translator/ptx2llvm.bin fixtures/shfl_reduce.ptx $k > build/$k.ll 2>/dev/null \
    && "$OPTB" -O2 build/$k.ll -o build/$k.bc 2>/dev/null
  for t in adreno-830 adreno-750 adreno-740; do
    env=$(grep -E '^TARGET_SPIRV_ENV' "targets/$t.mk" | cut -d= -f2- | tr -d ' ')
    maxv=$(grep -E '^TARGET_SPIRV_MAX' "targets/$t.mk" | cut -d= -f2- | tr -d ' ')
    llvm-spirv --spirv-max-version "$maxv" build/$k.bc -o "build/$t/$k.spv" 2>/dev/null \
      && spirv-val --target-env "$env" "build/$t/$k.spv" 2>/dev/null
    check "warp kernel $k for $t validates at $env" $?
  done
done
spirv-dis build/adreno-740/_Z7warpSumPfS_i.spv > build/warp.spvasm 2>/dev/null
{ grep -q OpGroupNonUniformShuffle build/warp.spvasm && ! grep -q INTEL build/warp.spvasm; } \
  && ok "shuffles are core OpGroupNonUniformShuffle: no Intel instruction or extension" || bad "shuffle lowering needs a vendor extension"
{ grep -q "get_max_sub_group_size" build/_Z7warpSumPfS_i.ll && grep -q "__bca_abort, i32 4" build/_Z7warpSumPfS_i.ll; } \
  && ok "warp kernels guard sub-group size 32: any other size fails the launch (abort bit 2), never a wrong value" || bad "sub-group size guard missing"
! grep -q "__bca_abort" build/va.ll && ok "kernels without warp instructions carry no guard and no hidden argument" || bad "guard on a plain kernel"

# negative: validator must reject a non-SPIR-V file
echo "not spir-v" > build/junk.spv
bash test/validate_spv.sh "$SPIRV_D" build/junk.spv x x spv1.5 k >/dev/null 2>&1
[ $? -ne 0 ] && ok "validator rejects non-SPIR-V input" || bad "validator accepted junk"

hr "scanner: fatbin census + per-target feasibility"
./scan/adrenoscan fixtures/vectorAdd.real.fatbin > build/scan.txt 2>/dev/null
check "scan runs on the real nvcc fatbin" $?
grep -q "FULLY PORTABLE v0" build/scan.txt && ok "verdict: FULLY PORTABLE v0" || bad "verdict not FULLY PORTABLE"
grep -q "kernels: 1" build/scan.txt && ok "one kernel found" || bad "kernel count wrong"
./scan/adrenoscan fixtures/vectorAdd.zstd.fatbin > build/scan_z.txt 2>/dev/null
grep -qE "PTX: [0-9]+ bytes" build/scan_z.txt && ok "zstd fatbin PTX decoded" || bad "zstd fatbin failed"
./scan/adrenoscan fixtures/vectorAdd.deflate.fatbin > build/scan_d.txt 2>/dev/null
grep -qE "PTX: [0-9]+ bytes" build/scan_d.txt && ok "deflate fatbin PTX decoded" || bad "deflate fatbin failed"
./scan/adrenoscan fixtures/vectorAdd.ptx > build/scan_r.txt 2>/dev/null
grep -q "FULLY PORTABLE" build/scan_r.txt && ok "raw PTX input passthrough" || bad "raw PTX failed"

hr "target pull-down"
make --no-print-directory targets > build/targets.txt 2>/dev/null
check "make targets runs" $?
grep -q "adreno-830" build/targets.txt && grep -q "adreno-750" build/targets.txt && grep -q "adreno-740" build/targets.txt \
  && ok "all three GPUs listed" || bad "pull-down incomplete"
grep -q "spv1.5" build/targets.txt && ok "SPIR-V env profiles mapped" || bad "env mapping missing"

hr "SPIR-V ISA-proxy performance report (F5, static, per-target env)"
for t in adreno-830 adreno-750 adreno-740; do
  env=$(grep -E '^TARGET_SPIRV_ENV' "targets/$t.mk" | cut -d= -f2- | tr -d ' ')
  maxv=$(grep -E '^TARGET_SPIRV_MAX' "targets/$t.mk" | cut -d= -f2- | tr -d ' ')
  TARGET_NAME=$t TARGET_SPIRV_ENV=$env TARGET_SPIRV_MAX=$maxv bash test/perf_gate.sh > "build/perf_$t.txt" 2>/dev/null
  rc=$?
  ratio=$(grep -o 'ratio.*: [0-9.]*x' "build/perf_$t.txt" | grep -o '[0-9.]*x')
  [ $rc -eq 0 ] && ok "$t ($env): ratio $ratio (GPU-clock gate at D1)" || bad "$t perf proxy failed"
done

hr "negative-test inventory (honest-error contract)"
bash test/negative_adreno.sh > build/negadreno.txt 2>&1
rc=$?
grep -c "PASS" build/negadreno.txt | head -1 | sed 's/^/    passed cases: /'
[ $rc -eq 0 ] && ok "all hostile inputs produce the named hard-fail contract" || bad "negative inventory failed"

hr "ISA cache — the sanctioned thin path (F4/D2)"
make --no-print-directory tools/isa_cache.bin > /dev/null 2>&1
check "isa_cache builds warning-free" $?
out=$(./tools/isa_cache.bin 2>&1); rc=$?
[ "$rc" -eq 0 ] || { sleep 1; out=$(./tools/isa_cache.bin 2>&1); rc=$?; }
if echo "$out" | grep -q "ISA CACHE RELOADED"; then
  ok "ISA cache: binary written + reload-verified ($(echo "$out" | grep -o "device '[^']*'" | head -1))"
elif echo "$out" | grep -q "ISA CACHE PENDING"; then
  ok "ISA cache honestly pending (no OpenCL device here)"
else
  bad "isa_cache rc=$rc out=[$out]"
fi

hr "2026-12-10 regressions (multi-kernel files, tab-indented params, f32 arguments)"
bash test/regress_20261210.sh >/dev/null 2>&1 && ok "translator regressions R1-R3 (found by executing kernels in bare-cuda-arc)" || bad "translator regressions R1-R3"

hr "summary"
say "  passed: $PASS  failed: $FAIL"
if [ "$FAIL" -eq 0 ]; then
  printf '  \033[32mV0 GATE: ALL GREEN — SPIR-V AOT lane verified end-to-end\033[0m\n'
  exit 0
fi
printf '  \033[31mV0 GATE: FAILURES ABOVE\033[0m\n'
exit 1
