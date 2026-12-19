package moe.rinn.mychu.storage

import java.io.File
import java.io.FileOutputStream
import moe.rinn.mychu.shared.storage.CourseRecordFilePort
import moe.rinn.mychu.shared.storage.RenameOutcome

/**
 * Android app-private file adapter for the isolated CourseRecordStore pilot.
 *
 * The root directory is injected by MyChuApplication and lives under
 * noBackupFilesDir, separate from production SharedPreferences and Dart files.
 * Writes fsync the file before same-directory rename; Java/Android File APIs
 * expose no directory fsync, so no power-loss durability is claimed here.
 */
class AndroidCourseRecordFilePort(private val root: File) : CourseRecordFilePort {
    private val safeName = Regex("^[A-Za-z0-9._-]{1,160}$")
    private val accountPattern = Regex("^[a-f0-9]{64}$")

    override fun listFileNames(accountHash: String): List<String> {
        val dir = accountDir(accountHash)
        if (!dir.isDirectory) return emptyList()
        return dir.listFiles()
            ?.filter { it.isFile && safeName.matches(it.name) }
            ?.map { it.name }
            ?: emptyList()
    }

    override fun readBytes(accountHash: String, fileName: String): ByteArray? {
        validateName(fileName)
        val file = File(accountDir(accountHash), fileName)
        if (!file.isFile || file.length() > MAX_READ_BYTES) return null
        return try {
            file.readBytes()
        } catch (_: Exception) {
            null
        }
    }

    override fun writeTempSynced(accountHash: String, tempName: String, bytes: ByteArray) {
        validateName(tempName)
        if (bytes.size > MAX_READ_BYTES) throw IllegalStateException("document too large")
        val dir = accountDir(accountHash)
        if (!dir.isDirectory && !dir.mkdirs()) {
            throw IllegalStateException("cannot create pilot directory")
        }
        val file = File(dir, tempName)
        try {
            FileOutputStream(file).use { stream ->
                stream.write(bytes)
                stream.flush()
                stream.fd.sync()
            }
        } catch (error: Exception) {
            runCatching { file.delete() }
            throw error
        }
    }

    override fun exists(accountHash: String, fileName: String): Boolean {
        validateName(fileName)
        return File(accountDir(accountHash), fileName).exists()
    }

    override fun renameNoReplace(
        accountHash: String,
        tempName: String,
        targetName: String,
    ): RenameOutcome {
        validateName(tempName)
        validateName(targetName)
        val dir = accountDir(accountHash)
        val temp = File(dir, tempName)
        val target = File(dir, targetName)
        if (!temp.isFile) return RenameOutcome.FAILED
        if (target.exists()) return RenameOutcome.TARGET_EXISTS
        return if (temp.renameTo(target)) {
            RenameOutcome.RENAMED
        } else if (target.exists()) {
            RenameOutcome.TARGET_EXISTS
        } else {
            RenameOutcome.FAILED
        }
    }

    override fun delete(accountHash: String, fileName: String): Boolean {
        validateName(fileName)
        val file = File(accountDir(accountHash), fileName)
        if (!file.exists()) return true
        return runCatching { file.delete() }.getOrDefault(false)
    }

    private fun accountDir(accountHash: String): File {
        if (!accountPattern.matches(accountHash)) {
            throw IllegalArgumentException("invalid account scope")
        }
        return File(root, accountHash)
    }

    private fun validateName(fileName: String) {
        require(safeName.matches(fileName) && !fileName.contains("..")) {
            "invalid pilot file name"
        }
    }

    private companion object {
        const val MAX_READ_BYTES = 1024 * 1024
    }
}
