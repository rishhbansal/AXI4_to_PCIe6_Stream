"""Run the current custom-FLIT bridge regression in Icarus or Vivado XSim."""
import argparse
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory


ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl"
TESTBENCH = ROOT / "tb" / "tb_bridge_regression.sv"
TOP = TESTBENCH.stem
PASS_MARKER = "PASS: payload, TKEEP, TLAST"


def run(command, workdir):
    result = subprocess.run(
        [str(arg) for arg in command], cwd=workdir, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
    )
    if result.returncode:
        print(result.stdout, end="", file=sys.stderr)
        raise subprocess.CalledProcessError(result.returncode, command)
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--vivado-bin", type=Path, help="Path to Vivado bin (default simulator: Icarus)")
    args = parser.parse_args()
    sources = sorted(RTL.glob("*.v"))

    with TemporaryDirectory(prefix="bridge-regression-") as workdir:
        if args.vivado_bin:
            bin_dir = args.vivado_bin.resolve()
            suffix = ".bat" if sys.platform == "win32" else ""
            xvlog, xelab, xsim = (bin_dir / (name + suffix) for name in ("xvlog", "xelab", "xsim"))
            run([xvlog, "-i", RTL, *sources], workdir)
            run([xvlog, "-sv", TESTBENCH], workdir)
            run([xelab, TOP, "-s", TOP], workdir)
            output = run([xsim, TOP, "-runall"], workdir)
        else:
            run(["iverilog", "-g2012", "-I", RTL, "-s", TOP, "-o", "bridge.vvp", *sources, TESTBENCH], workdir)
            output = run(["vvp", "bridge.vvp"], workdir)

    print(output, end="")
    return 0 if PASS_MARKER in output else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except subprocess.CalledProcessError as error:
        sys.exit(f"{Path(error.cmd[0]).name} exited with status {error.returncode}")
    except OSError as error:
        sys.exit(str(error))
