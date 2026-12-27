@{
    # Rules for modules that don't fit one script with a window and a console
    ExcludeRules = @(
        'PSAvoidUsingWriteHost'
        'PSAvoidUsingPositionalParameters'
        'PSUseSingularNouns'
        'PSUseShouldProcessForStateChangingFunctions'
        'PSReviewUnusedParameter'            # doesn't see script parameters used inside functions
        'PSAvoidOverwritingBuiltInCmdlets'   # Write-Log is not built in
    )
    Rules        = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.0')
        }
    }
}
