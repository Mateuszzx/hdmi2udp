-------------------------------------------------------------------------
-- h264_pmbhead (hdmi2udp, not part of hardh264): headers for P slices of
-- hardh264, merged with the CAVLC output, in hardh264's "wide bits" format
-- (VE right-aligned, VL = length) for h264tobytes. CLK domain.
--
-- P slice header (nal_unit_type 1, nal_ref_idc 1), for the SPS/PPS used by
-- hdmi2udp (log2_max_frame_num 4, poc type 2, one reference frame, PPS with
-- deblocking_filter_control_present_flag = 1):
--   0x21 | ue(FIRSTMB) | ue(0) P | ue(0) pps | frame_num u(4)
--   | num_ref_idx_active_override 0 | ref_pic_list_modification_l0 0
--   | adaptive_ref_pic_marking 0 | se(QP-26) | ue(1) deblocking off
-- frame_num counts P slices since the last I slice (that one is 0).
-- Queued 64 CLK after NEWSLICE rises, after h264_out's prefix.
--
-- Macroblocks: h264buffer_p raises MBREQ (with MBZERO) when one is ready;
-- MBGO follows within a few cycles (held until MBREQ falls).
--   MBZERO = 1: P_Skip, only counted (mb_skip_run).
--   MBZERO = 0: two header words are queued: ue(mb_skip_run), then
--     mb_type 0 (P_L0_16x16) | mvd 0,0 | cbp 47 (inter code 12) | mb_qp_delta 0
--   The buffer marks the first block of each coded macroblock (CAVLC SIN,
--   which comes back as VS on that block's output words). In P slices the
--   CAVLC output goes through a FIFO here, and the queued header words go out
--   just before the word that starts their macroblock. So the buffer never
--   waits for CAVLC to drain before a macroblock.
-- End of slice (ALIGN): once CAVLC is idle (BUSYIN low for QUIET cycles) and
-- everything here is out: ue(mb_skip_run) if any, then the RBSP stop bit and
-- alignment with the same pattern hardh264 uses (which also ends the NAL in
-- h264tobytes).
-------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;

entity h264_pmbhead is
	generic (
		FIRSTMB : integer := 0;		--first_mb_in_slice
		QUIET : integer := 4		--CLK cycles of CAVLC idle before the slice end
	);
	port (
		CLK : in std_logic;
		NEWSLICE : in std_logic;	--slice start (level, >= 2 CLK)
		PSLICE : in std_logic;		--this slice is P (stable for the slice)
		QP : in std_logic_vector(5 downto 0);
		MBREQ : in std_logic;
		MBZERO : in std_logic;
		MBGO : out std_logic := '0';
		ALIGN : in std_logic;		--end of slice (one CLK edge)
		BUSYIN : in std_logic;		--CAVLC collecting, holding or outputting a block
		--CAVLC output (taken in P slices)
		CVE : in std_logic_vector(24 downto 0);
		CVL : in std_logic_vector(4 downto 0);
		CVALID : in std_logic;
		CVS : in std_logic;
		--merged output
		VE : out std_logic_vector(24 downto 0) := (others => '0');
		VL : out std_logic_vector(4 downto 0) := (others => '0');
		VALID : out std_logic := '0';
		SKIPS : out std_logic_vector(15 downto 0) := (others => '0');	--P_Skips in the last P slice
		OVERFLOW : out std_logic := '0'		--a FIFO overflowed (sticky)
	);
end h264_pmbhead;

architecture hw of h264_pmbhead is
	-- floor(log2(v)), v >= 1
	function msb(v : unsigned) return natural is
	begin
		for i in v'high downto 0 loop
			if v(i) = '1' then
				return i;
			end if;
		end loop;
		return 0;
	end function;
	-- ue(v): VE = v+1 right-aligned (leading zeros are implicit), VL = 2*msb(v+1)+1
	function ue_ve(v : unsigned(11 downto 0)) return std_logic_vector is
	begin
		return std_logic_vector(resize(resize(v, 13) + 1, 25));
	end function;
	function ue_vl(v : unsigned(11 downto 0)) return std_logic_vector is
	begin
		return std_logic_vector(to_unsigned(2 * msb(resize(v, 13) + 1) + 1, 5));
	end function;
	-- se(v) -> its ue code number
	function se_code(x : integer) return unsigned is
	begin
		if x > 0 then
			return to_unsigned(2 * x - 1, 12);
		else
			return to_unsigned(-2 * x, 12);
		end if;
	end function;

	constant FM : unsigned(11 downto 0) := to_unsigned(FIRSTMB, 12);
	-- FIFO entries: flag & VE & VL (31 bits). Header FIFO flag: 1 = macroblock
	-- header (waits for its macroblock), 0 = free (goes out at once). CAVLC FIFO
	-- flag: 1 = first word of a macroblock.
	type Tfifo is array(natural range <>) of std_logic_vector(30 downto 0);
	signal hf : Tfifo(0 to 7) := (others => (others => '0'));
	signal hwp, hrp : unsigned(2 downto 0) := (others => '0');
	signal hn : unsigned(3 downto 0) := (others => '0');
	signal cf : Tfifo(0 to 31) := (others => (others => '0'));
	signal cwp, crp : unsigned(4 downto 0) := (others => '0');
	signal cn : unsigned(5 downto 0) := (others => '0');

	type Tst is (S_IDLE, S_WAIT, S_SH0, S_SH1, S_SH2, S_SH3, S_SH4, S_MB1, S_AL1);
	signal st : Tst := S_IDLE;
	signal nsd : std_logic := '0';
	signal wcnt : unsigned(6 downto 0) := (others => '0');
	signal quietc : unsigned(6 downto 0) := (others => '0');
	signal fnum : unsigned(3 downto 0) := (others => '0');
	signal skip : unsigned(11 downto 0) := (others => '0');
	signal nskip : unsigned(15 downto 0) := (others => '0');
	signal alignp : std_logic := '0';
	signal mbgoi : std_logic := '0';
	signal qpcode : unsigned(11 downto 0);
	signal quiet_ok : std_logic;
	signal mbask : std_logic;		--a macroblock is waiting for MBGO
	signal cvs_prev : std_logic := '0';		--VS of the last CAVLC word
	signal hdr_left : unsigned(1 downto 0) := "10";	--header words still due before the next macroblock
	-- header FIFO push (decided by the state machine below)
	signal hpush : std_logic;
	signal hdata : std_logic_vector(30 downto 0);
begin
	MBGO <= mbgoi;
	qpcode <= se_code(to_integer(unsigned(QP)) - 26);
	quiet_ok <= '1' when quietc = QUIET and cn = 0 and hn = 0 else '0';
	mbask <= '1' when PSLICE = '1' and MBREQ = '1' and mbgoi = '0' else '0';

	-- what goes into the header FIFO this cycle
process(st, skip, fnum, qpcode, alignp, quiet_ok, mbask, MBZERO)
begin
	hpush <= '0';
	hdata <= (others => '0');
	case st is
	when S_SH0 =>	--NAL header
		hpush <= '1'; hdata <= '0' & std_logic_vector(to_unsigned(16#21#, 25)) & "01000";
	when S_SH1 =>	--first_mb_in_slice
		hpush <= '1'; hdata <= '0' & ue_ve(FM) & ue_vl(FM);
	when S_SH2 =>	--slice_type 0 (P), pps 0, frame_num, 3 flags = 0
		hpush <= '1';
		hdata <= '0' & std_logic_vector(resize(unsigned'("11") & fnum & unsigned'("000"), 25)) & "01001";
	when S_SH3 =>	--slice_qp_delta
		hpush <= '1'; hdata <= '0' & ue_ve(qpcode) & ue_vl(qpcode);
	when S_SH4 =>	--disable_deblocking_filter_idc = 1
		hpush <= '1'; hdata <= '0' & std_logic_vector(to_unsigned(2, 25)) & "00011";
	when S_IDLE =>
		if mbask = '1' then
			if MBZERO = '0' then	--mb_skip_run of a coded macroblock
				hpush <= '1'; hdata <= '1' & ue_ve(skip) & ue_vl(skip);
			end if;
		elsif alignp = '1' and quiet_ok = '1' and skip /= 0 then	--final skip run
			hpush <= '1'; hdata <= '0' & ue_ve(skip) & ue_vl(skip);
		end if;
	when S_MB1 =>	--1 | 1 | 1 | 0001101 | 1
		hpush <= '1'; hdata <= '1' & std_logic_vector(to_unsigned(2#11100011011#, 25)) & "01011";
	when S_AL1 =>	--stop bit + alignment (+ NAL end), as hardh264's align word
		hpush <= '1'; hdata <= '0' & '0' & x"030080" & "01000";
	when others =>
		null;
	end case;
end process;

process(CLK)
	variable cin : boolean;
	variable hpop, cpop : boolean;
	variable hhead, chead : std_logic_vector(30 downto 0);
begin
	if rising_edge(CLK) then
		VALID <= '0';
		nsd <= NEWSLICE;
		if BUSYIN = '1' or CVALID = '1' then
			quietc <= (others => '0');
		elsif quietc /= QUIET then
			quietc <= quietc + 1;
		end if;
		if ALIGN = '1' and PSLICE = '1' then
			alignp <= '1';
		end if;
		if mbgoi = '1' and MBREQ = '0' then
			mbgoi <= '0';
		end if;

		-- ---- CAVLC words in (P slices)
		cin := CVALID = '1' and PSLICE = '1';
		if cin then
			cvs_prev <= CVS;
			cf(to_integer(cwp)) <= (CVS and not cvs_prev) & CVE & CVL;
			cwp <= cwp + 1;
			if cn = 32 then
				OVERFLOW <= '1';
			end if;
		end if;

		-- ---- merged output: free header words at once; the two header words
		-- of a macroblock just before its first CAVLC word
		cpop := false;
		hpop := false;
		hhead := hf(to_integer(hrp));
		chead := cf(to_integer(crp));
		if hn /= 0 and hhead(30) = '0' then
			VE <= hhead(29 downto 5); VL <= hhead(4 downto 0); VALID <= '1';
			hpop := true;
		elsif cn /= 0 then
			if chead(30) = '1' and hdr_left /= 0 then
				if hn /= 0 then		--queued when the buffer asked for MBGO, so here by now
					VE <= hhead(29 downto 5); VL <= hhead(4 downto 0); VALID <= '1';
					hpop := true;
					hdr_left <= hdr_left - 1;
				end if;
			else
				VE <= chead(29 downto 5); VL <= chead(4 downto 0); VALID <= '1';
				cpop := true;
				if chead(30) = '1' then
					hdr_left <= "10";	--the next macroblock's header is due again
				end if;
			end if;
		end if;
		if hpop then
			hrp <= hrp + 1;
		end if;
		if cpop then
			crp <= crp + 1;
		end if;
		if cin and not cpop then
			cn <= cn + 1;
		elsif cpop and not cin then
			cn <= cn - 1;
		end if;
		if hpush = '1' then
			hf(to_integer(hwp)) <= hdata;
			hwp <= hwp + 1;
			if hn = 8 then
				OVERFLOW <= '1';
			end if;
		end if;
		if hpush = '1' and not hpop then
			hn <= hn + 1;
		elsif hpush = '0' and hpop then
			hn <= hn - 1;
		end if;

		-- ---- state machine
		if NEWSLICE = '1' and nsd = '0' then
			mbgoi <= '0';
			alignp <= '0';
			skip <= (others => '0');
			nskip <= (others => '0');
			hdr_left <= "10";
			cvs_prev <= '0';
			if PSLICE = '1' then
				fnum <= fnum + 1;
				wcnt <= (others => '0');
				st <= S_WAIT;
			else
				fnum <= (others => '0');
				st <= S_IDLE;
			end if;
		else
			case st is
			when S_WAIT =>	--let h264_out send its prefix first
				wcnt <= wcnt + 1;
				if wcnt = 63 then
					st <= S_SH0;
				end if;
			when S_SH0 => st <= S_SH1;
			when S_SH1 => st <= S_SH2;
			when S_SH2 => st <= S_SH3;
			when S_SH3 => st <= S_SH4;
			when S_SH4 => st <= S_IDLE;
			when S_IDLE =>
				if mbask = '1' then
					if MBZERO = '1' then
						skip <= skip + 1;
						nskip <= nskip + 1;
						mbgoi <= '1';
					else	--its ue(mb_skip_run) is queued now (above)
						skip <= (others => '0');
						st <= S_MB1;
					end if;
				elsif alignp = '1' and quiet_ok = '1' then
					skip <= (others => '0');	--the final skip run is queued now, if any
					st <= S_AL1;
				end if;
			when S_MB1 =>
				mbgoi <= '1';
				st <= S_IDLE;
			when S_AL1 =>
				alignp <= '0';
				SKIPS <= std_logic_vector(nskip);
				st <= S_IDLE;
			end case;
		end if;
	end if;
end process;
end hw;
