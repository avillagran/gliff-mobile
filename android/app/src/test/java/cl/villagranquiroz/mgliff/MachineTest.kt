package cl.villagranquiroz.mgliff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MachineTest {
    @Test
    fun addresses() {
        assertEquals(Address("me", "box", null), Address.parse("me@box"))
        assertEquals(Address("me", "192.168.1.31", 2222), Address.parse(" me@192.168.1.31:2222 "))
        assertEquals(Address("me", "fe80::1", null), Address.parse("me@fe80::1"))
        assertEquals(Address("me", "[fe80::1]", 22), Address.parse("me@[fe80::1]:22"))
        assertEquals(Address("me@corp", "box", null), Address.parse("me@corp@box"))
        for (text in listOf("", "box", "@box", "me@", "me@box:", "me@box:0", "me@box:99999", "me@my box")) {
            assertNull(text, Address.parse(text))
        }
    }

    @Test
    fun anotherComputerDoesNotInheritTrust() {
        val machine = Machine(address = "me@one").trusting(TrustedKey(22, "k"))
        val list = listOf(machine)
        assertEquals(1, list.with(machine.copy(name = "One")).single().trustedKeys.size)
        assertEquals(0, list.with(machine.copy(address = "me@two")).single().trustedKeys.size)
    }

    @Test
    fun aNewKeyReplacesTheOneOfItsPort() {
        val machine = Machine().trusting(TrustedKey(22, "a")).trusting(TrustedKey(2222, "b")).trusting(TrustedKey(22, "c"))
        assertEquals(listOf(TrustedKey(2222, "b"), TrustedKey(22, "c")), machine.trustedKeys)
    }

    @Test
    fun savedMachinesComeBack() {
        val machine = Machine(name = "Box", address = "me@box").trusting(TrustedKey(22, "k"))
        assertEquals(machine, Machine.fromJson(machine.toJson()))
    }
}
