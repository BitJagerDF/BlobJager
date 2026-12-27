@{
    RootModule           = 'BlobJager.psm1'
    ModuleVersion        = '0.0.1'
    GUID                 = 'd9d577d6-b5f2-497b-8e39-8cd00a5170a7'
    Author               = 'BitJager'
    Copyright            = '(c) 2026 BitJager. MIT License.'
    Description          = 'PowerShell backup for Windows Servers and Workstations to Azure Blob Storage.'
    PowerShellVersion    = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')

    # Name every public command here: wildcards make module discovery slow and hide mistakes.
    FunctionsToExport    = @()
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()

    PrivateData          = @{
        PSData = @{
            Tags       = @('Backup', 'Azure', 'Blob', 'Storage', 'Windows')
            LicenseUri = 'https://github.com/BitJagerDF/BlobJager/blob/main/LICENSE'
            ProjectUri = 'https://github.com/BitJagerDF/BlobJager'
        }
    }
}
