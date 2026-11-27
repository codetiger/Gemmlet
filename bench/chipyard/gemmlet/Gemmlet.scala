// SPDX-FileCopyrightText: 2026 Harishankar Narayanan
// SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
//
// Gemmlet in a Chipyard SoC (bench/chipyard/gemmlet/README.md):
//   1. Peripheral attachment (GemmletRocketConfig, GemmletFbusConfig, GemmletOneIdConfig):
//      registers hang off PBUS (TileLink -> AXI4, 4-byte beats), irq_o feeds PLIC (ibus.fromSync),
//      and gml_axi_mem joins SBUS (16 B) or FBUS (8 B) coherently via AXI4 -> TileLink.
//   2. RoCC attachment (GemmletRoccConfig): custom-0 instructions reach registers directly inside
//      RocketTile (gml_rocc_regs / gml_top_rocc), irq_o drives rocc_interrupt (mip.rocc), and
//      gml_axi_mem joins SBUS coherently through LazyRoCC.tlNode.
package chipyard.gemmlet

import chisel3._
import chisel3.experimental.IntParam
import chisel3.util.HasBlackBoxInline
import org.chipsalliance.cde.config.{Config, Field, Parameters}
import freechips.rocketchip.amba.axi4._
import freechips.rocketchip.diplomacy._
import freechips.rocketchip.interrupts.{IntSourceNode, IntSourcePortSimple}
import freechips.rocketchip.resources.SimpleDevice
import freechips.rocketchip.subsystem.{BaseSubsystem, FBUS, PBUS, SBUS}
import freechips.rocketchip.tile.{BuildRoCC, HasCoreParameters, LazyRoCC, LazyRoCCModuleImp, OpcodeSet}
import freechips.rocketchip.tilelink._
import testchipip.soc.{SubsystemInjector, SubsystemInjectorKey}

case class GemmletParams(address: BigInt = 0x10040000L, tile: Int = 8, root: String = "/gml",
                          lines: Int = 4, wrIds: Int = 4, fifoDepth: Int = 8, maxOut: Int = 16,
                          sbus: Boolean = true, epiLanes: Int = 4)
case object GemmletKey extends Field[Option[GemmletParams]](None)

object GemmletSources {
  private def read(f: String) = {
    val src = scala.io.Source.fromFile(f)
    try src.mkString finally src.close()
  }
  def inlineVerilog(root: String, shim: String): String = {
    val files = scala.io.Source.fromFile(s"$root/rtl/files.f").getLines().map(_.trim).filter(_.nonEmpty)
      .map(f => s"$root/$f").toSeq :+ s"$root/bench/chipyard/gemmlet/vsrc/$shim"
    "`define GML_NO_PORT_DEFAULTS\n" + files.map(f => s"// ---- $f\n" + read(f)).mkString("\n")
  }
}

class GemmletBlackBox(params: GemmletParams, idBits: Int, midBits: Int)
    extends BlackBox(Map("T" -> IntParam(params.tile), "ID_W" -> IntParam(idBits), "MID_W" -> IntParam(midBits),
      "LINES" -> IntParam(params.lines), "WR_IDS" -> IntParam(params.wrIds),
      "FIFO_DEPTH" -> IntParam(params.fifoDepth), "MAX_OUT" -> IntParam(params.maxOut),
      "EPI_LANES" -> IntParam(params.epiLanes)))
    with HasBlackBoxInline {
  override def desiredName = "gml_chipyard"
  val vb = 16 * params.tile
  val io = IO(new Bundle {
    val clock = Input(Clock())
    val reset = Input(Bool())
    val irq = Output(Bool())
    val s_awid = Input(UInt(idBits.W)); val s_awaddr = Input(UInt(32.W)); val s_awprot = Input(UInt(3.W))
    val s_awvalid = Input(Bool()); val s_awready = Output(Bool())
    val s_wdata = Input(UInt(32.W)); val s_wstrb = Input(UInt(4.W))
    val s_wvalid = Input(Bool()); val s_wready = Output(Bool())
    val s_bid = Output(UInt(idBits.W)); val s_bresp = Output(UInt(2.W))
    val s_bvalid = Output(Bool()); val s_bready = Input(Bool())
    val s_arid = Input(UInt(idBits.W)); val s_araddr = Input(UInt(32.W)); val s_arprot = Input(UInt(3.W))
    val s_arvalid = Input(Bool()); val s_arready = Output(Bool())
    val s_rid = Output(UInt(idBits.W)); val s_rdata = Output(UInt(32.W)); val s_rresp = Output(UInt(2.W))
    val s_rlast = Output(Bool()); val s_rvalid = Output(Bool()); val s_rready = Input(Bool())
    val m_arid = Output(UInt(midBits.W)); val m_araddr = Output(UInt(32.W)); val m_arlen = Output(UInt(8.W))
    val m_arsize = Output(UInt(3.W)); val m_arburst = Output(UInt(2.W)); val m_arprot = Output(UInt(3.W))
    val m_arcache = Output(UInt(4.W)); val m_arqos = Output(UInt(4.W)); val m_arregion = Output(UInt(4.W))
    val m_arvalid = Output(Bool()); val m_arready = Input(Bool())
    val m_rid = Input(UInt(midBits.W)); val m_rdata = Input(UInt(vb.W)); val m_rresp = Input(UInt(2.W))
    val m_rlast = Input(Bool()); val m_rvalid = Input(Bool()); val m_rready = Output(Bool())
    val m_awid = Output(UInt(midBits.W)); val m_awaddr = Output(UInt(32.W)); val m_awlen = Output(UInt(8.W))
    val m_awsize = Output(UInt(3.W)); val m_awburst = Output(UInt(2.W)); val m_awprot = Output(UInt(3.W))
    val m_awcache = Output(UInt(4.W)); val m_awqos = Output(UInt(4.W)); val m_awregion = Output(UInt(4.W))
    val m_awvalid = Output(Bool()); val m_awready = Input(Bool())
    val m_wdata = Output(UInt(vb.W)); val m_wstrb = Output(UInt((vb / 8).W)); val m_wlast = Output(Bool())
    val m_wvalid = Output(Bool()); val m_wready = Input(Bool())
    val m_bid = Input(UInt(midBits.W)); val m_bresp = Input(UInt(2.W)); val m_bvalid = Input(Bool())
    val m_bready = Output(Bool())
  })
  setInline("gml_chipyard_all.sv", GemmletSources.inlineVerilog(params.root, "gml_chipyard.sv"))
}

class GemmletAXI(params: GemmletParams)(implicit p: Parameters) extends LazyModule {
  val portBytes = 2 * params.tile
  val device = new SimpleDevice("gemmlet", Seq("gemmlet,gml-1"))
  val intNode = IntSourceNode(IntSourcePortSimple(num = 1, resources = device.int))
  val regNode = AXI4SlaveNode(Seq(AXI4SlavePortParameters(
    slaves = Seq(AXI4SlaveParameters(
      address = Seq(AddressSet(params.address, 0xfff)),
      resources = device.reg,
      regionType = RegionType.UNCACHED,
      executable = false,
      supportsWrite = TransferSizes(1, 4),
      supportsRead = TransferSizes(1, 4),
      interleavedId = Some(0))),
    beatBytes = 4)))
  val memNode = AXI4MasterNode(Seq(AXI4MasterPortParameters(
    masters = Seq(if (params.wrIds == 0)
      AXI4MasterParameters(name = "gemmlet", id = IdRange(0, 1), maxFlight = Some(params.maxOut))
    else
      AXI4MasterParameters(name = "gemmlet", id = IdRange(0, params.lines + params.wrIds), maxFlight = Some(1))))))

  lazy val module = new LazyModuleImp(this) {
    val (s, se) = regNode.in(0)
    val (m, me) = memNode.out(0)
    val (io_int, _) = intNode.out(0)
    val bb = Module(new GemmletBlackBox(params, se.bundle.idBits, me.bundle.idBits))
    bb.io.clock := clock
    bb.io.reset := reset.asBool
    io_int(0) := bb.io.irq
    // registers (slave)
    bb.io.s_awid := s.aw.bits.id; bb.io.s_awaddr := s.aw.bits.addr; bb.io.s_awprot := s.aw.bits.prot
    bb.io.s_awvalid := s.aw.valid; s.aw.ready := bb.io.s_awready
    bb.io.s_wdata := s.w.bits.data; bb.io.s_wstrb := s.w.bits.strb
    bb.io.s_wvalid := s.w.valid; s.w.ready := bb.io.s_wready
    s.b.bits.id := bb.io.s_bid; s.b.bits.resp := bb.io.s_bresp
    s.b.valid := bb.io.s_bvalid; bb.io.s_bready := s.b.ready
    bb.io.s_arid := s.ar.bits.id; bb.io.s_araddr := s.ar.bits.addr; bb.io.s_arprot := s.ar.bits.prot
    bb.io.s_arvalid := s.ar.valid; s.ar.ready := bb.io.s_arready
    s.r.bits.id := bb.io.s_rid; s.r.bits.data := bb.io.s_rdata; s.r.bits.resp := bb.io.s_rresp
    s.r.bits.last := bb.io.s_rlast; s.r.valid := bb.io.s_rvalid; bb.io.s_rready := s.r.ready
    // memory (master)
    m.ar.bits := 0.U.asTypeOf(m.ar.bits)
    m.ar.bits.id := bb.io.m_arid
    m.ar.bits.addr := bb.io.m_araddr; m.ar.bits.len := bb.io.m_arlen; m.ar.bits.size := bb.io.m_arsize
    m.ar.bits.burst := bb.io.m_arburst; m.ar.bits.prot := bb.io.m_arprot
    m.ar.bits.cache := bb.io.m_arcache; m.ar.bits.qos := bb.io.m_arqos
    m.ar.valid := bb.io.m_arvalid; bb.io.m_arready := m.ar.ready
    bb.io.m_rid := m.r.bits.id
    bb.io.m_rdata := m.r.bits.data; bb.io.m_rresp := m.r.bits.resp; bb.io.m_rlast := m.r.bits.last
    bb.io.m_rvalid := m.r.valid; m.r.ready := bb.io.m_rready
    m.aw.bits := 0.U.asTypeOf(m.aw.bits)
    m.aw.bits.id := bb.io.m_awid
    m.aw.bits.addr := bb.io.m_awaddr; m.aw.bits.len := bb.io.m_awlen; m.aw.bits.size := bb.io.m_awsize
    m.aw.bits.burst := bb.io.m_awburst; m.aw.bits.prot := bb.io.m_awprot
    m.aw.bits.cache := bb.io.m_awcache; m.aw.bits.qos := bb.io.m_awqos
    m.aw.valid := bb.io.m_awvalid; bb.io.m_awready := m.aw.ready
    m.w.bits := 0.U.asTypeOf(m.w.bits)
    m.w.bits.data := bb.io.m_wdata; m.w.bits.strb := bb.io.m_wstrb; m.w.bits.last := bb.io.m_wlast
    m.w.valid := bb.io.m_wvalid; bb.io.m_wready := m.w.ready
    bb.io.m_bid := m.b.bits.id
    bb.io.m_bresp := m.b.bits.resp; bb.io.m_bvalid := m.b.valid; m.b.ready := bb.io.m_bready
  }
}

class GemmletRoccBlackBox(params: GemmletParams, xLen: Int, midBits: Int)
    extends BlackBox(Map("T" -> IntParam(params.tile), "XLEN" -> IntParam(xLen), "MID_W" -> IntParam(midBits),
      "LINES" -> IntParam(params.lines), "WR_IDS" -> IntParam(params.wrIds),
      "FIFO_DEPTH" -> IntParam(params.fifoDepth), "MAX_OUT" -> IntParam(params.maxOut),
      "EPI_LANES" -> IntParam(params.epiLanes)))
    with HasBlackBoxInline {
  override def desiredName = "gml_chipyard_rocc"
  val vb = 16 * params.tile
  val io = IO(new Bundle {
    val clock = Input(Clock())
    val reset = Input(Bool())
    val rocc_cmd_valid = Input(Bool()); val rocc_cmd_ready = Output(Bool())
    val rocc_cmd_inst_funct = Input(UInt(7.W))
    val rocc_cmd_inst_rs2 = Input(UInt(5.W)); val rocc_cmd_inst_rs1 = Input(UInt(5.W))
    val rocc_cmd_inst_xd = Input(Bool()); val rocc_cmd_inst_xs1 = Input(Bool()); val rocc_cmd_inst_xs2 = Input(Bool())
    val rocc_cmd_inst_rd = Input(UInt(5.W)); val rocc_cmd_inst_opcode = Input(UInt(7.W))
    val rocc_cmd_rs1 = Input(UInt(xLen.W)); val rocc_cmd_rs2 = Input(UInt(xLen.W))
    val rocc_cmd_status_prv = Input(UInt(2.W))
    val rocc_resp_valid = Output(Bool()); val rocc_resp_ready = Input(Bool())
    val rocc_resp_rd = Output(UInt(5.W)); val rocc_resp_data = Output(UInt(xLen.W))
    val rocc_busy = Output(Bool()); val rocc_interrupt = Output(Bool())
    val m_arid = Output(UInt(midBits.W)); val m_araddr = Output(UInt(32.W)); val m_arlen = Output(UInt(8.W))
    val m_arsize = Output(UInt(3.W)); val m_arburst = Output(UInt(2.W)); val m_arprot = Output(UInt(3.W))
    val m_arcache = Output(UInt(4.W)); val m_arqos = Output(UInt(4.W)); val m_arregion = Output(UInt(4.W))
    val m_arvalid = Output(Bool()); val m_arready = Input(Bool())
    val m_rid = Input(UInt(midBits.W)); val m_rdata = Input(UInt(vb.W)); val m_rresp = Input(UInt(2.W))
    val m_rlast = Input(Bool()); val m_rvalid = Input(Bool()); val m_rready = Output(Bool())
    val m_awid = Output(UInt(midBits.W)); val m_awaddr = Output(UInt(32.W)); val m_awlen = Output(UInt(8.W))
    val m_awsize = Output(UInt(3.W)); val m_awburst = Output(UInt(2.W)); val m_awprot = Output(UInt(3.W))
    val m_awcache = Output(UInt(4.W)); val m_awqos = Output(UInt(4.W)); val m_awregion = Output(UInt(4.W))
    val m_awvalid = Output(Bool()); val m_awready = Input(Bool())
    val m_wdata = Output(UInt(vb.W)); val m_wstrb = Output(UInt((vb / 8).W)); val m_wlast = Output(Bool())
    val m_wvalid = Output(Bool()); val m_wready = Input(Bool())
    val m_bid = Input(UInt(midBits.W)); val m_bresp = Input(UInt(2.W)); val m_bvalid = Input(Bool())
    val m_bready = Output(Bool())
  })
  setInline("gml_chipyard_rocc_all.sv", GemmletSources.inlineVerilog(params.root, "gml_chipyard_rocc.sv"))
}

class GemmletRoCC(val params: GemmletParams)(implicit p: Parameters) extends LazyRoCC(OpcodeSet.custom0) {
  val portBytes = 2 * params.tile
  val memNode = AXI4MasterNode(Seq(AXI4MasterPortParameters(
    masters = Seq(if (params.wrIds == 0)
      AXI4MasterParameters(name = "gemmlet-rocc", id = IdRange(0, 1), maxFlight = Some(params.maxOut))
    else
      AXI4MasterParameters(name = "gemmlet-rocc", id = IdRange(0, params.lines + params.wrIds), maxFlight = Some(1))))))
  tlNode := TLFIFOFixer(TLFIFOFixer.all) := TLWidthWidget(portBytes) := AXI4ToTL() :=
    AXI4UserYanker(Some(16)) := AXI4Fragmenter() := memNode
  override lazy val module = new GemmletRoCCModuleImp(this)
}

class GemmletRoCCModuleImp(outer: GemmletRoCC)(implicit p: Parameters)
    extends LazyRoCCModuleImp(outer) with HasCoreParameters {
  val (m, me) = outer.memNode.out(0)
  val bb = Module(new GemmletRoccBlackBox(outer.params, xLen, me.bundle.idBits))
  bb.io.clock := clock
  bb.io.reset := reset.asBool

  // Unused HellaCache / FPU ports
  io.mem.req.valid := false.B
  io.mem.s1_kill := false.B
  io.mem.s2_kill := false.B
  io.mem.keep_clock_enabled := false.B
  io.fpu_req.valid := false.B
  io.fpu_resp.ready := false.B

  // RoCC command & response
  bb.io.rocc_cmd_valid := io.cmd.valid
  io.cmd.ready := bb.io.rocc_cmd_ready
  bb.io.rocc_cmd_inst_funct := io.cmd.bits.inst.funct
  bb.io.rocc_cmd_inst_rs2 := io.cmd.bits.inst.rs2
  bb.io.rocc_cmd_inst_rs1 := io.cmd.bits.inst.rs1
  bb.io.rocc_cmd_inst_xd := io.cmd.bits.inst.xd
  bb.io.rocc_cmd_inst_xs1 := io.cmd.bits.inst.xs1
  bb.io.rocc_cmd_inst_xs2 := io.cmd.bits.inst.xs2
  bb.io.rocc_cmd_inst_rd := io.cmd.bits.inst.rd
  bb.io.rocc_cmd_inst_opcode := io.cmd.bits.inst.opcode
  bb.io.rocc_cmd_rs1 := io.cmd.bits.rs1
  bb.io.rocc_cmd_rs2 := io.cmd.bits.rs2
  bb.io.rocc_cmd_status_prv := io.cmd.bits.status.prv

  io.resp.valid := bb.io.rocc_resp_valid
  bb.io.rocc_resp_ready := io.resp.ready
  io.resp.bits.rd := bb.io.rocc_resp_rd
  io.resp.bits.data := bb.io.rocc_resp_data
  io.busy := bb.io.rocc_busy
  io.interrupt := bb.io.rocc_interrupt

  // AXI4 memory master -> TileLink SBUS
  m.ar.bits := 0.U.asTypeOf(m.ar.bits)
  m.ar.bits.id := bb.io.m_arid
  m.ar.bits.addr := bb.io.m_araddr; m.ar.bits.len := bb.io.m_arlen; m.ar.bits.size := bb.io.m_arsize
  m.ar.bits.burst := bb.io.m_arburst; m.ar.bits.prot := bb.io.m_arprot
  m.ar.bits.cache := bb.io.m_arcache; m.ar.bits.qos := bb.io.m_arqos
  m.ar.valid := bb.io.m_arvalid; bb.io.m_arready := m.ar.ready
  bb.io.m_rid := m.r.bits.id
  bb.io.m_rdata := m.r.bits.data; bb.io.m_rresp := m.r.bits.resp; bb.io.m_rlast := m.r.bits.last
  bb.io.m_rvalid := m.r.valid; m.r.ready := bb.io.m_rready
  m.aw.bits := 0.U.asTypeOf(m.aw.bits)
  m.aw.bits.id := bb.io.m_awid
  m.aw.bits.addr := bb.io.m_awaddr; m.aw.bits.len := bb.io.m_awlen; m.aw.bits.size := bb.io.m_awsize
  m.aw.bits.burst := bb.io.m_awburst; m.aw.bits.prot := bb.io.m_awprot
  m.aw.bits.cache := bb.io.m_awcache; m.aw.bits.qos := bb.io.m_awqos
  m.aw.valid := bb.io.m_awvalid; bb.io.m_awready := m.aw.ready
  m.w.bits := 0.U.asTypeOf(m.w.bits)
  m.w.bits.data := bb.io.m_wdata; m.w.bits.strb := bb.io.m_wstrb; m.w.bits.last := bb.io.m_wlast
  m.w.valid := bb.io.m_wvalid; bb.io.m_wready := m.w.ready
  bb.io.m_bid := m.b.bits.id
  bb.io.m_bresp := m.b.bits.resp; bb.io.m_bvalid := m.b.valid; m.b.ready := bb.io.m_bready
}

case object GemmletInjector extends SubsystemInjector((p, baseSubsystem) => {
  p(GemmletKey).foreach { params =>
    implicit val q: Parameters = p
    val pbus = baseSubsystem.locateTLBusWrapper(PBUS)
    val mbus = baseSubsystem.locateTLBusWrapper(if (params.sbus) SBUS else FBUS)
    val gml = pbus { LazyModule(new GemmletAXI(params)) }
    baseSubsystem.ibus.fromSync := gml.intNode
    pbus.coupleTo("gemmlet") {
      gml.regNode := AXI4UserYanker() := AXI4Buffer() := TLToAXI4() :=
        TLFragmenter(4, pbus.blockBytes, holdFirstDeny = true) := TLWidthWidget(pbus.beatBytes) := _
    }
    mbus.coupleFrom("gemmlet") {
      _ := TLFIFOFixer(TLFIFOFixer.all) := TLWidthWidget(gml.portBytes) := AXI4ToTL() := AXI4UserYanker(Some(16)) := AXI4Fragmenter() := gml.memNode
    }
  }
})

class WithGemmlet(params: GemmletParams = GemmletParams()) extends Config((site, here, up) => {
  case GemmletKey => Some(params)
  case SubsystemInjectorKey => up(SubsystemInjectorKey) + GemmletInjector
})

class WithGemmletRoCC(params: GemmletParams = GemmletParams()) extends Config((site, here, up) => {
  case BuildRoCC => Seq((p: Parameters) => LazyModule(new GemmletRoCC(params)(p)))
})

// System bus, an ID per read line slot and per write (the recommended peripheral attachment)
class GemmletRocketConfig extends Config(
  new WithGemmlet ++
  new freechips.rocketchip.rocket.WithNHugeCores(1) ++
  new chipyard.config.WithSystemBusWidth(128) ++
  new chipyard.config.AbstractConfig)

// RoCC custom-0 register attachment + system bus AXI4 DMA with multi-ID reordering
class GemmletRoccConfig extends Config(
  new WithGemmletRoCC ++
  new freechips.rocketchip.rocket.WithNHugeCores(1) ++
  new chipyard.config.WithSystemBusWidth(128) ++
  new chipyard.config.AbstractConfig)

// Front bus (8 bytes wide), an ID per read line slot and per write
class GemmletFbusConfig extends Config(
  new WithGemmlet(GemmletParams(sbus = false)) ++
  new freechips.rocketchip.rocket.WithNHugeCores(1) ++
  new chipyard.config.WithSystemBusWidth(128) ++
  new chipyard.config.AbstractConfig)

// Front bus, single in-order AXI ID
class GemmletOneIdConfig extends Config(
  new WithGemmlet(GemmletParams(sbus = false, wrIds = 0)) ++
  new freechips.rocketchip.rocket.WithNHugeCores(1) ++
  new chipyard.config.WithSystemBusWidth(128) ++
  new chipyard.config.AbstractConfig)
