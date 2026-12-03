# Encrypts connection credentials with the public key of an on-premises data gateway member, as the Fabric
# connections API requires for connectivityType OnPremisesGateway.
function Join-Bytes([byte[][]]$Arrays) {
    $out = [byte[]]::new(($Arrays | Measure-Object Length -Sum).Sum)
    $o = 0
    foreach ($a in $Arrays) { [Array]::Copy($a, 0, $out, $o, $a.Length); $o += $a.Length }
    $out
}
function Protect-GatewayCredential([object]$PublicKey, [string]$Json) {
    # Gateway credential envelope: RSA-OAEP-SHA256 wraps the AES-256 and HMAC-SHA256 keys; the payload is AES-CBC with an HMAC.
    $aesKey = [byte[]]::new(32); $iv = [byte[]]::new(16); $signKey = [byte[]]::new(64)
    foreach ($b in $aesKey, $iv, $signKey) { [Security.Cryptography.RandomNumberGenerator]::Fill($b) }
    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Mode = 'CBC'; $aes.Padding = 'PKCS7'; $aes.Key = $aesKey; $aes.IV = $iv
    $plain = [Text.Encoding]::UTF8.GetBytes($Json)
    $cipher = $aes.CreateEncryptor().TransformFinalBlock($plain, 0, $plain.Length)
    $alg = [byte[]](0, 0)
    $hmac = [Security.Cryptography.HMACSHA256]::new($signKey)
    $signature = $hmac.ComputeHash((Join-Bytes @($alg, $iv, $cipher)))
    $rsa = [Security.Cryptography.RSA]::Create()
    $rsa.ImportParameters([Security.Cryptography.RSAParameters]@{
        Modulus = [Convert]::FromBase64String($PublicKey.modulus); Exponent = [Convert]::FromBase64String($PublicKey.exponent) })
    $keys = $rsa.Encrypt((Join-Bytes @([byte[]](0, 1), $aesKey, $signKey)), [Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
    [Convert]::ToBase64String($keys) + [Convert]::ToBase64String((Join-Bytes @($alg, $signature, $iv, $cipher)))
}
# Builds the credentials block of a gateway connection: one encrypted copy per cluster member.
function New-GatewayCredentials([object[]]$Members, [string]$UserName, [string]$Password, [string]$Type = 'Basic') {
    $json = @{ credentialData = @(
        @{ name = 'username'; value = $UserName }
        @{ name = 'password'; value = $Password }
    ) } | ConvertTo-Json -Depth 3 -Compress
    @{
        credentialType = $Type
        values = @($Members | ForEach-Object { @{ gatewayId = $_.id; encryptedCredentials = (Protect-GatewayCredential $_.publicKey $json) } })
    }
}
