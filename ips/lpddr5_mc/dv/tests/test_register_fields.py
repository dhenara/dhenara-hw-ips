"""Check software-visible field boundaries against the APB contract."""

import json
import unittest
from pathlib import Path

from contracts.configuration import RegisterBank, example_configuration, register_image, validate_register_image

IP = Path(__file__).resolve().parents[2]
SCHEMA = json.loads((IP / "config/contracts/registers.json").read_text())


class RegisterFieldTests(unittest.TestCase):
    def test_interrupt_byte_strobes_and_reserved_bits(self):
        bank = RegisterBank(SCHEMA, 2)
        bank.access(0, "IRQ_MASK", True, 0xFFFFFFFF)
        self.assertEqual(bank.access(1, "IRQ_MASK", strobes=0), 0x1FFF)
        bank.access(1, "IRQ_MASK", True, 0xFFFFE000, strobes=2)
        self.assertEqual(bank.access(0, "IRQ_MASK", strobes=0), 0xFF)

        bank.hardware_update(0, "IRQ_STATUS", 0x1FFF)
        bank.access(1, "IRQ_STATUS", True, 0xFFFFFFFF, strobes=2)
        self.assertEqual(bank.access(0, "IRQ_STATUS", strobes=0), 0xFF)
        with self.assertRaisesRegex(ValueError, "reserved status bits"):
            bank.hardware_update(0, "IRQ_STATUS", 1 << 13)
        self.assertEqual(bank.access(1, "IRQ_STATUS", strobes=0), 0xFF)

    def test_error_info_channel_and_operation_boundary(self):
        bank = RegisterBank(SCHEMA, 2)
        bank.hardware_update(1, "ERROR_INFO", 0x3FFFF)
        with self.assertRaisesRegex(ValueError, "reserved status bits"):
            bank.hardware_update(1, "ERROR_INFO", 1 << 18)
        self.assertEqual(bank.access(1, "ERROR_INFO", strobes=0), 0x3FFFF)
        self.assertEqual(bank.access(0, "ERROR_INFO", strobes=0), 0)

    def test_generated_diagnostic_masks(self):
        header = (IP / "sw/generated/lpddr5_mc_registers.h").read_text().splitlines()
        package = (IP / "rtl/generated/lpddr5_mc_register_pkg.sv").read_text().splitlines()
        for field, mask in (("IRQ_STATUS_EVENTS", 0x1FFF), ("IRQ_MASK_EVENTS", 0x1FFF), ("ERROR_INFO_VALUE", 0x3FFFF)):
            with self.subTest(field=field):
                name = f"LPDDR5_MC_{field}_MASK"
                self.assertTrue(f"#define {name} UINT32_C(0x{mask:08x})" in header, name)
                self.assertTrue(f"  localparam logic [31:0] {name} = 32'h{mask:08x};" in package, name)

    def test_age_step_reset_requires_initial_programming(self):
        profile = json.loads((IP / "config/contracts/profiles.json").read_text())["profiles"][0]
        config = example_configuration()
        image = register_image(SCHEMA, profile, config)
        self.assertEqual(image["AGE_STEP"], 1)
        validate_register_image(image, profile, config, SCHEMA)
        image["AGE_STEP"] = RegisterBank(SCHEMA, 2).access(0, "AGE_STEP", strobes=0)
        self.assertEqual(image["AGE_STEP"], 256)
        with self.assertRaisesRegex(ValueError, "configuration/profile image mismatch"):
            validate_register_image(image, profile, config, SCHEMA)
