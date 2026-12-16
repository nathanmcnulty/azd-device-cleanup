Describe 'Compiled notification workflow contract' {
    BeforeAll {
        $root=Split-Path $PSScriptRoot -Parent
        . (Join-Path $PSScriptRoot 'helpers/NotificationExpressionModel.ps1')
        # CI verifies byte parity with the production Bicep before running Pester.
        $template=Get-Content (Join-Path $root 'infra/main.json') -Raw | ConvertFrom-Json -Depth 100 -DateKind String
        $workflowTemplates=@($template.resources|Where-Object type -eq 'Microsoft.Resources/deployments'|ForEach-Object {$_.properties.template}|Where-Object { @($_.resources|Where-Object type -eq 'Microsoft.Logic/workflows').Count -gt 0 })
        if($workflowTemplates.Count -ne 1){throw 'Expected exactly one production notification child template.'}
        $script:workflowTemplate=$workflowTemplates[0]
        $script:workflow=@($workflowTemplate.resources|Where-Object type -eq 'Microsoft.Logic/workflows')
        if($workflow.Count -ne 1){throw 'Expected exactly one production notification workflow.'}
        $script:definition=Resolve-TestCompiledArmValue $workflow[0].properties.definition $workflowTemplate.variables
        $script:routingActions=$definition.actions.Validate_envelope.actions
        $script:routes=@(
            @{outer='Forward_to_downstream_webhook';post='Post_notification';parameter='notificationWebhookUrl';body='@triggerBody()'},
            @{outer='Forward_to_teams';post='Post_teams';parameter='teamsWebhookUrl';body="@triggerBody()?['data']?['teams']"},
            @{outer='Forward_to_email';post='Post_email';parameter='emailWebhookUrl';body="@triggerBody()?['data']?['email']"}
        )
    }
    It 'has three sibling routes whose failures cannot block another route by runAfter dependency' {
        @($routingActions.PSObject.Properties | Where-Object Name -like 'Forward_to_*').Count | Should -Be 3
        foreach($route in $routes){
            $action=$routingActions.($route.outer)
            @($action.runAfter.PSObject.Properties.Name) | Should -Be @('Accept_notification')
            $action.runAfter.Accept_notification | Should -Be @('Succeeded')
            $action.type | Should -Be 'If'
            $action.else.actions.PSObject.Properties.Name.Count | Should -Be 0
            $action.actions.($route.post).inputs.body | Should -Be $route.body
        }
    }
    It 'uses protected HTTPS parameters and hides each HTTP action input/output' {
        foreach($route in $routes){
            $definition.parameters.($route.parameter).type | Should -Be 'SecureString'
            $definition.parameters.($route.parameter).defaultValue | Should -Be ''
            $post=$routingActions.($route.outer).actions.($route.post)
            $post.inputs.method | Should -Be 'POST'
            $post.inputs.uri | Should -Match 'uriScheme\(parameters'
            $post.inputs.uri | Should -Match "'https'"
            $post.runtimeConfiguration.secureData.properties | Should -Contain 'inputs'
            $post.runtimeConfiguration.secureData.properties | Should -Contain 'outputs'
            $post.operationOptions | Should -Be 'DisableAsyncPattern'
        }
    }
    It 'blocks history content access without restricting trigger calls or action execution' {
        $accessControl=$workflow[0].properties.accessControl
        @($accessControl.PSObject.Properties.Name) | Should -Be @('contents')
        @($accessControl.contents.allowedCallerIpAddresses).Count | Should -Be 1
        $accessControl.contents.allowedCallerIpAddresses[0].addressRange | Should -BeExactly '0.0.0.0-0.0.0.0'
    }
    It 'records status-only diagnostics after acceptance and all three independent routes finish' {
        $diagnostics=$routingActions.Record_route_diagnostics
        $diagnostics.type | Should -BeExactly 'Compose'
        @($diagnostics.runAfter.PSObject.Properties.Name | Sort-Object) |
            Should -Be @('Accept_notification', 'Forward_to_downstream_webhook', 'Forward_to_email', 'Forward_to_teams')
        $diagnostics.runAfter.Accept_notification | Should -Be @('Succeeded')
        foreach($route in $routes){
            $diagnostics.runAfter.($route.outer) | Should -Be @('Succeeded', 'Failed', 'Skipped', 'TimedOut')
        }
        @($diagnostics.inputs.PSObject.Properties.Name | Sort-Object) |
            Should -Be @('emailRouteStatus', 'envelopeRouteStatus', 'teamsRouteStatus')
        foreach($output in $definition.outputs.PSObject.Properties){
            $diagnostics.inputs.($output.Name) | Should -BeExactly $output.Value.value
        }
        $definition.actions.Validate_envelope.else.actions.PSObject.Properties.Name |
            Should -Not -Contain 'Record_route_diagnostics'
    }
    It 'defaults added routes off and creates the workflow only when enabled and absent' {
        $template.parameters.logicAppTeamsWebhookUrl.type | Should -Be 'secureString'
        $template.parameters.logicAppEmailWebhookUrl.type | Should -Be 'secureString'
        $template.parameters.logicAppTeamsWebhookUrl.defaultValue | Should -Be ''
        $template.parameters.logicAppEmailWebhookUrl.defaultValue | Should -Be ''
        $workflow[0].condition | Should -BeExactly "[and(parameters('logicAppNotificationsEnabled'), not(contains(parameters('existingAssets'), 'w')))]"
        $routingActions.Forward_to_teams.expression | Should -Be "@not(empty(parameters('teamsWebhookUrl')))"
        $routingActions.Forward_to_email.expression | Should -Be "@not(empty(parameters('emailWebhookUrl')))"
    }
    It 'uses a provider structural projection while preserving both immutable component files' {
        $definition.triggers.manual.operationOptions | Should -Be 'EnableSchemaValidation'
        $definition.triggers.manual.inputs.method | Should -Be 'POST'
        $schema=Get-Content (Join-Path $root 'contracts/notifications/notification-envelope.schema.json') -Raw|ConvertFrom-Json -Depth 100
        $compiledSchema=$definition.triggers.manual.inputs.schema
        if($compiledSchema -is [string]){
            if($compiledSchema -notmatch "^\[variables\('([^']+)'\)\]$"){throw 'Unexpected compiled trigger schema expression.'}
            $schemaVariable=$workflowTemplate.variables.PSObject.Properties[$Matches[1]]
            if($null -eq $schemaVariable){throw 'Missing compiled trigger schema variable.'}
            $compiledSchema=$schemaVariable.Value
        }
        @($compiledSchema.required) | Should -Be @($schema.required)
        @($compiledSchema.properties.schemaVersion.enum) | Should -Be @($schema.properties.schemaVersion.const)
        $compiledSchema.PSObject.Properties.Name | Should -Not -Contain '$defs'
        ($compiledSchema|ConvertTo-Json -Depth 100 -Compress) | Should -Not -Match '"\$ref"|"pattern"|"const"|"format"'
        $lock=Get-Content (Join-Path $root 'azd-components.lock.json') -Raw|ConvertFrom-Json -Depth 100
        $lock.components.Count | Should -Be 1
        $lock.components[0].id | Should -Be 'notification-contracts'
        $lock.components[0].sourceRevision | Should -Be '6dc5841a3156b904b89f0f4ff8d97207a26ec15a'
        foreach($file in $lock.components[0].files){(Get-FileHash (Join-Path $root $file.target)).Hash.ToLowerInvariant()|Should -Be $file.sha256}
    }
    It 'exposes only child HTTP action status, including skipped, without raw response or destination values' {
        @($definition.outputs.PSObject.Properties).Count | Should -Be 3
        foreach($output in $definition.outputs.PSObject.Properties){
            $output.Value.type | Should -Be 'String'
            $output.Value.value | Should -Match "^@coalesce\(actions\('Post_"
            $output.Value.value | Should -Match "\?\['status'\], 'Skipped'\)$"
        }
    }
}
