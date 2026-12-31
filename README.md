# AXI4-Stream to PAM4 FLIT Bridge

SARCATHON 2026 RTL demonstrator with two 512-bit AXI4-Stream inputs, packet-locked round-robin arbitration, a custom 256-byte FLIT, and a four-lane parallel Gray-coded PAM4 symbol interface. The link uses a single synchronous clock and a matched TX/RX pair. PCIe 6.0 inspired the FLIT size and PAM4 interface. Host interoperability requires a PCIe endpoint and PHY.

## Custom FLIT format

Transmit the lowest byte first over eight 256-bit transfers. The AXI data width is 512 bits and each beat has 64 `TKEEP` bits.

| Byte offsets | Fields |
| --- | --- |
| 0–191 | Up to three 64-byte payload beats in transfer order |
| 192–215 | One 64-bit `TKEEP` mask per payload beat |
| 216–219 | Header. Bits 15:0 are the sequence number, 17:16 are the beat count (1–3), bit 18 is end-of-packet, bit 19 is source, and bits 31:20 are reserved |
| 220–249 | Zero padding |
| 250–253 | Reflected IEEE CRC-32 over bytes 0–249, stored least-significant byte first |
| 254–255 | 12-bit extended Hamming SEC-DED parity in the low bits and four reserved zero bits at the top |

Invalid data lanes and absent beats are zero-filled. The receiver reproduces each beat's `TKEEP`, including sparse masks and a zero mask carrying `TLAST`. TX closes a FLIT on an accepted `TLAST` or when it collects three beats. RX applies FEC before CRC and drops frames that fail validation.

## Integration

Connect `axi4_pcie6_bridge_top` to `pcie6_phy_to_protocol` using the symbol buses, valid, start, end, and `phy_ready`. Connect the demapper to `pcie6_flit_depacketizer` with the 256-bit bus and its valid, start, end, and `flit_rx_ready` signals. Both interfaces transfer only when valid and ready are high at the clock edge. If inserting a transport between TX and RX, it must carry backpressure or provide equivalent FIFO reservation.

RX reserves a FIFO slot when it accepts a start, flags malformed framing through `framing_err`, and resynchronizes at the next start. Telemetry outputs are one-cycle pulses. Integrity checking and recovery operate on individual FLITs. If a FLIT in a larger AXI packet is rejected, earlier beats may already have been delivered. Packet recovery is the responsibility of the surrounding system.

## Regression and physical design

Run the current self-checking regression from the repository root:

```powershell
python scripts/run_all_tests.py --vivado-bin C:/AMDDesignTools/2026.1/Vivado/bin
```

With a recent Icarus Verilog release that supports `-g2012`, run the same test by omitting `--vivado-bin`. The test checks valid bytes, per-beat masks, packet boundaries, arbitration, wire CRC, FEC, malformed frames, reset, and a full RX FIFO under sustained stalls.

The TX synthesis top is still `axi4_pcie6_bridge_top`. Add `rtl/` to the Verilog include search path so TX and RX use the shared FLIT layout. The checked-in [OpenLane config](flow/config.json), [OpenLane setup script](flow/setup_and_run_gds.sh), and [generic Yosys script](flow/run_yosys_synth.tcl) include this path. For generic synthesis from the repository root, run `yosys -c flow/run_yosys_synth.tcl`. To include RX in physical implementation, instantiate the TX, demapper, and depacketizer in the system top and constrain that top.

The existing GDSII files, timing results, and older testbenches are historical artifacts for the previous wire format. See the [previous revision](https://github.com/rishhbansal/AXI4_to_PCIe6_Stream/tree/be44104a366dcd79c5fceaa9d5525118e144ae39) for the original results and test flow. Regenerate the netlist, timing, layout, DRC, and LVS results for this revision.

## License

Developed for SARCATHON 2026. Released under the Apache-2.0 License.
