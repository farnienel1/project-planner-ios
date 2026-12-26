//
//  CreateClientView.swift
//  Project Planner
//
//  Created by Assistant on 20/10/2025.
//

import SwiftUI

struct CreateClientView: View {
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject private var smartCache: SmartCacheService
    @Environment(\.presentationMode) var presentationMode
    var onCreated: ((Client) -> Void)? = nil
    
    @State private var clientName = ""
    @State private var clientEmail = ""
    @State private var clientPhone = ""
    @State private var clientAddress = ""
    @State private var isLoading = false
    @State private var showingAlert = false
    @State private var alertMessage = ""
    
    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Client Information")) {
                    TextField("Client Name", text: $clientName)
                        .accessibilityIdentifier("createClient.clientName")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    
                    TextField("Email", text: $clientEmail)
                        .accessibilityIdentifier("createClient.email")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.emailAddress)
                        .autocapitalization(.none)
                    
                    TextField("Phone", text: $clientPhone)
                        .accessibilityIdentifier("createClient.phone")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.phonePad)
                    
                    TextField("Address", text: $clientAddress)
                        .accessibilityIdentifier("createClient.address")
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                }
                
                Section {
                    Button(action: createClient) {
                        HStack {
                            if isLoading {
                                ProgressView()
                                    .scaleEffect(0.8)
                            }
                            Text("Create Client")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(isFormValid && canSave ? PPColor.brand : Color.gray,
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .accessibilityIdentifier("createClient.createClient")
                    .disabled(!isFormValid || isLoading || !canSave)

                    if !canSave {
                        OnlineOnlyNotice(action: .saveClient, isOnline: smartCache.isOnline)
                    }
                }
                .listRowBackground(Color.clear)
            }
            .scrollContentBackground(.hidden)
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("New Client")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .navigationBarItems(
                leading: Button("Cancel") {
                    presentationMode.wrappedValue.dismiss()
                }
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("createClient.cancel")
            )
            .alert("Client Created", isPresented: $showingAlert) {
                Button("OK") {
                    presentationMode.wrappedValue.dismiss()
                }
                    .accessibilityIdentifier("createClient.ok")
            } message: {
                Text(alertMessage)
            }
        }
    }
    
    /// RULEBOOK §2 `clients.save`: online only, so its buttons are grey with no signal.
    private var canSave: Bool { OfflinePolicy.isEnabled(.saveClient, isOnline: smartCache.isOnline) }

    private var isFormValid: Bool {
        return !clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    
    private func createClient() {
        guard isFormValid else { return }
        
        isLoading = true
        
        // Create a simple client with the provided information
        let newClient = Client(
            name: clientName.trimmingCharacters(in: .whitespacesAndNewlines),
            contactPerson: nil,
            email: clientEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : clientEmail.trimmingCharacters(in: .whitespacesAndNewlines),
            phone: clientPhone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : clientPhone.trimmingCharacters(in: .whitespacesAndNewlines),
            address: clientAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : clientAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        
        // Add the client to the store
        Task {
            await projectStore.addClient(newClient)
            onCreated?(newClient)
            
            DispatchQueue.main.async {
                isLoading = false
                alertMessage = "Client '\(newClient.name)' has been created successfully!"
                showingAlert = true
            }
            // Local result: addClient reports no failure; the store keeps and retries the write.
            Feedback.saved(true)
        }
    }
}

#Preview {
    CreateClientView()
        .environmentObject(ProjectStore())
        .environmentObject(SmartCacheService())
}
