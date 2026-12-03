#requires -Version 5.1
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$p=Join-Path $PSScriptRoot 'enable-esterium-backup-role.ps1'
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($p,[ref]$tokens,[ref]$errors)
if(@($errors).Count){throw 'Parse failure'}
'PASS: PowerShell parser'
$admins=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$system=[Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$reader=$null
# Only pure ACL helpers. No maintenance entrypoint, PostgreSQL or actual secret files.
foreach($name in 'New-SecretAcl','Assert-SecretAcl','Assert-PostgresRootDescriptor'){
 $n=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
 if($n.Count -ne 1){throw 'Helper missing'}
 . ([scriptblock]::Create($n[0].Extent.Text))
}
function Assert-ProtectedChain([string]$Path) {}
function Get-Acl {param([string]$LiteralPath) $script:fixture}
$dir=New-SecretAcl $true $true
$file=New-SecretAcl $false
$plain=New-SecretAcl $true
function Test-Case($name,$actual,$expected,$inherited,$wantPass){
 $script:fixture=$actual
 $ok=$true
 try{Assert-SecretAcl 'synthetic' $expected $inherited}catch{$ok=$false}
 if($ok -ne $wantPass){throw "FAIL $name"}
 "PASS $name"
}
$inherited=[Security.AccessControl.FileSecurity]::new()
$inherited.SetSecurityDescriptorSddlForm('O:BAG:BAD:AI(A;ID;FA;;;SY)(A;ID;FA;;;BA)')
Test-Case 'prepared directory OI/CI' $dir $dir $false $true
Test-Case 'original explicit directory' $plain $plain $false $true
Test-Case 'reject wrong inheritance flags' $dir $plain $false $false
Test-Case 'prepared inherited file' $inherited $file $true $true
Test-Case 'reject inherited file in explicit mode' $inherited $file $false $false
Test-Case 'reject explicit file in inherited mode' $file $file $true $false
$extra=[Security.AccessControl.FileSecurity]::new()
$extra.SetSecurityDescriptorSddlForm('O:BAG:BAD:AI(A;ID;FA;;;SY)(A;ID;FA;;;BA)(A;ID;FR;;;BU)')
Test-Case 'reject extra Users ACE' $extra $file $true $false
$wrong=[Security.AccessControl.FileSecurity]::new()
$wrong.SetSecurityDescriptorSddlForm('O:SYG:BAD:AI(A;ID;FA;;;SY)(A;ID;FA;;;BA)')
Test-Case 'reject wrong owner' $wrong $file $true $false
$weak=[Security.AccessControl.FileSecurity]::new()
$weak.SetSecurityDescriptorSddlForm('O:BAG:BAD:AI(A;ID;FR;;;SY)(A;ID;FA;;;BA)')
Test-Case 'reject rights mismatch' $weak $file $true $false
$sid='S-1-5-21-111-222-333-1001'
$valid='O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1301bf;;;'+$sid+')'
function Test-Root($name,$sddl,$wantPass){
 $ok=$true
 try{Assert-PostgresRootDescriptor ([Security.AccessControl.RawSecurityDescriptor]::new($sddl)) $sid}catch{$ok=$false}
 if($ok -ne $wantPass){throw "FAIL $name"}
 "PASS $name"
}
Test-Root 'service Modify exact' $valid $true
Test-Root 'service owner accepted' ($valid.Replace('O:BA','O:'+$sid)) $true
Test-Root 'reject service FullControl' ($valid.Replace('0x1301bf','FA')) $false
Test-Root 'reject extra identity' ($valid+'(A;OICI;FR;;;BU)') $false
Test-Root 'reject missing inheritance protection' ($valid.Replace('D:P','D:')) $false
Test-Root 'reject missing propagation' ($valid.Replace('OICI;0x1301bf',';0x1301bf')) $false
Test-Root 'reject insufficient service permissions' ($valid.Replace('0x1301bf','FR')) $false
Get-FileHash -LiteralPath $p
'PASS: 16 synthetic ACL cases. No activation or database access.'
