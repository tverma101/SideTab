package com.sidescreen.app

import android.content.Context
import android.util.Base64
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.security.KeyStore
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PairedHostStorageInstrumentedTest {
    private lateinit var context: Context
    private lateinit var storage: PairedHostStorage
    private lateinit var prefsName: String
    private lateinit var keyAlias: String

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        val suffix = System.nanoTime().toString()
        prefsName = "paired_host_test_$suffix"
        keyAlias = "sidescreen_pairing_token_test_$suffix"
        storage = PairedHostStorage(context, prefsName, keyAlias)
        storage.clear()
    }

    @After
    fun tearDown() {
        storage.clear()
        context.getSharedPreferences(prefsName, Context.MODE_PRIVATE).edit().clear().commit()
        val store = androidKeyStore()
        if (store.containsAlias(keyAlias)) {
            store.deleteEntry(keyAlias)
        }
    }

    @Test
    fun saveUsesEncryptedFieldsAndRoundTripsThroughAndroidKeyStore() {
        val token = ByteArray(32) { index -> (index * 11 + 5).toByte() }
        val entry = PairedHostStorage.Entry("192.168.1.22", 54321, token, "Test Mac")

        storage.save(entry)

        val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        assertFalse(prefs.contains("token_b64"))
        assertNotNull(prefs.getString("token_iv_b64", null))
        assertNotNull(prefs.getString("token_ciphertext_b64", null))
        assertTrue(androidKeyStore().containsAlias(keyAlias))

        val restored = PairedHostStorage(context, prefsName, keyAlias).load()
        assertNotNull(restored)
        assertArrayEquals(token, restored!!.token)
    }

    @Test
    fun legacyPlaintextTokenMigratesOnceAndIsRemoved() {
        val token = ByteArray(32) { index -> (255 - index).toByte() }
        val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        prefs.edit()
            .putString("host", "10.0.0.8")
            .putInt("port", 54321)
            .putString("mac_name", "Legacy Mac")
            .putString(
                "token_b64",
                Base64.encodeToString(token, Base64.NO_WRAP or Base64.NO_PADDING),
            )
            .commit()

        val restored = storage.load()

        assertNotNull(restored)
        assertArrayEquals(token, restored!!.token)
        assertFalse(prefs.contains("token_b64"))
        assertNotNull(prefs.getString("token_iv_b64", null))
        assertNotNull(prefs.getString("token_ciphertext_b64", null))
        assertTrue(androidKeyStore().containsAlias(keyAlias))
    }

    @Test
    fun clearRemovesPreferencesAndAndroidKeyStoreAlias() {
        val token = ByteArray(32) { index -> (index + 1).toByte() }
        storage.save(PairedHostStorage.Entry("10.0.0.10", 54321, token, "Test Mac"))
        assertTrue(androidKeyStore().containsAlias(keyAlias))

        storage.clear()

        val prefs = context.getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        assertTrue(prefs.all.isEmpty())
        assertFalse(androidKeyStore().containsAlias(keyAlias))
        assertNull(storage.load())
    }

    private fun androidKeyStore(): KeyStore =
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
}
